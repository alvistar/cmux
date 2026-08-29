import CmuxSwiftRender
import Foundation

/// Supervises an out-of-process sidebar **render** worker and relays the
/// host's scene/geometry/pointer traffic to it, so neither an interpreter
/// fault nor a renderer fault from untrusted sidebar source can crash the
/// host.
///
/// Unlike ``InterpreterClient`` (request/response, returns a `RenderNode` the
/// host renders), the render worker interprets *and renders* the file in its
/// own process and shares the resulting layer tree with the window server;
/// the host only ever receives the remote context id and ``ButtonAction``
/// values via ``events``.
///
/// Supervision model:
/// - The worker spawns lazily on the first send and is reused.
/// - On spawn, the cached last geometry and scene are replayed, so a crashed
///   worker comes back showing the current sidebar without host involvement.
/// - Every scene carries a sequence number the worker acks after committing;
///   if an ack misses the deadline the worker is presumed hung and discarded
///   (the next send relaunches it).
/// - A worker death (EOF on its pipe) just drops the child; the host's
///   periodic scene updates relaunch it within a tick.
public actor RenderWorkerClient {
    /// A remounting sidebar normally has one subscriber. Keep a bounded
    /// ceiling so a caller that repeatedly subscribes without consuming or
    /// cancelling streams cannot retain an unbounded continuation table.
    private static let maximumSubscribers = 32

    /// Location of the worker executable (the app re-executes its own binary).
    nonisolated let executableURL: URL
    /// Arguments for the worker process (the render-worker mode flag).
    nonisolated let arguments: [String]
    /// Extra environment for the worker process (used by tests for fault injection).
    nonisolated let extraEnvironment: [String: String]
    /// Optional cache key for owners that reuse a client only for one source.
    public nonisolated let sourceKey: String?
    /// How long to wait for a scene ack before declaring the worker hung.
    nonisolated let ackTimeout: Duration
    /// Synchronously readable mirror of the live worker's context id, so a
    /// remounting sidebar surface can adopt the layer without an async hop.
    public nonisolated let contextCache = RemoteContextCache()

    private var subscribers: [Int: AsyncStream<RenderWorkerEvent>.Continuation] = [:]
    private var nextSubscriberID = 0
    /// The live worker's announced context id, replayed to late subscribers so
    /// a remounted sidebar surface picks the layer back up immediately.
    private var currentContextId: UInt32?

    private var child: RenderChild?
    private var generation = 0
    private var nextSceneSeq: UInt64 = 1
    /// Highest scene seq we are still waiting on an ack for, with its watchdog.
    private var pendingAckSeq: UInt64?
    private var ackWatchdog: Task<Void, Never>?
    /// Replayed on every (re)spawn so the worker can rebuild the current view.
    private var lastScene: RenderScene?
    private var lastGeometry: RenderSurfaceGeometry?

    /// Creates a client that launches `executableURL` on demand.
    ///
    /// - Parameters:
    ///   - executableURL: The worker binary to run.
    ///   - arguments: Arguments for the worker process (the re-exec-self
    ///     factory passes the render-worker mode flag).
    ///   - sourceKey: Optional owner-defined key for cache/substitution checks.
    ///   - ackTimeout: Deadline for a scene ack before the worker is treated
    ///     as hung and discarded. Defaults to 3 seconds.
    ///   - extraEnvironment: Additional environment for the worker process.
    public init(
        executableURL: URL,
        arguments: [String] = [],
        sourceKey: String? = nil,
        ackTimeout: Duration = .seconds(3),
        environment extraEnvironment: [String: String] = [:]
    ) {
        self.executableURL = executableURL
        self.arguments = arguments
        self.sourceKey = sourceKey
        self.ackTimeout = RenderWorkerDeadline.clamp(ackTimeout)
        self.extraEnvironment = extraEnvironment
    }

    /// Subscribes to context announcements and button actions.
    ///
    /// Each call returns an independent stream, so sidebar surfaces can come
    /// and go (SwiftUI remounts on provider/file switches) without tearing
    /// down event delivery for everyone else. A new subscriber immediately
    /// receives the live worker's current context id, if any.
    public func subscribe() -> AsyncStream<RenderWorkerEvent> {
        let (stream, continuation) = AsyncStream<RenderWorkerEvent>.makeStream(
            bufferingPolicy: .bufferingOldest(64)
        )
        guard subscribers.count < Self.maximumSubscribers else {
            continuation.finish()
            return stream
        }
        let id = nextSubscriberID
        nextSubscriberID &+= 1
        // Subscriber callbacks are external consumers. Keep a bounded
        // mailbox so a stalled surface cannot make worker events accumulate
        // without limit.
        continuation.onTermination = { [weak self] _ in
            Task { [weak self] in await self?.unsubscribe(id) }
        }
        subscribers[id] = continuation
        if let currentContextId {
            continuation.yield(.context(currentContextId))
        }
        return stream
    }

    private func unsubscribe(_ id: Int) {
        subscribers.removeValue(forKey: id)
    }

    private func broadcast(_ event: RenderWorkerEvent) {
        for continuation in subscribers.values {
            continuation.yield(event)
        }
    }

    /// Sends the current scene (file + data context + insets) to the worker,
    /// spawning or respawning it if needed. Never throws and never blocks on
    /// the worker: a dead pipe just drops the child for the next send.
    public func updateScene(
        filePath: String,
        state: [String: SwiftValue],
        topInset: Double,
        bottomInset: Double
    ) {
        let scene = RenderScene(
            seq: nextSceneSeq,
            filePath: filePath,
            state: state,
            topInset: topInset,
            bottomInset: bottomInset
        )
        guard scene.isWithinSecurityLimits() else { return }
        nextSceneSeq &+= 1
        lastScene = scene
        send(.scene(scene), ackSequence: scene.seq)
    }

    /// Tells the worker the host surface's size or backing scale changed.
    public func resize(_ geometry: RenderSurfaceGeometry) {
        guard geometry.isWithinSecurityLimits() else { return }
        guard geometry != lastGeometry else { return }
        lastGeometry = geometry
        send(.resize(geometry))
    }

    /// Forwards a pointer interaction to be replayed in the worker.
    public func forward(_ event: RenderPointerEvent) {
        guard event.isWithinSecurityLimits() else { return }
        send(.pointer(event))
    }

    /// Forwards an explicit reload request (host notifications don't cross
    /// the process boundary).
    public func requestReload(names: [String]?) {
        let message = RenderWorkerInbound.reloadSidebars(names)
        guard message.isWithinSecurityLimits() else { return }
        send(message)
    }

    /// Terminates the worker. The next send relaunches it. Call from the
    /// owner's teardown (e.g. when the sidebar disappears).
    public func shutdown() {
        discardWorker()
    }

    // MARK: - Sending

    private func send(
        _ message: RenderWorkerInbound,
        ackSequence: UInt64? = nil
    ) {
        guard message.isWithinSecurityLimits() else { return }
        guard let outbound = RenderWorkerOutboundWrite(
            message: message,
            remainingRelaunches: 1,
            ackSequence: ackSequence
        ) else {
            return
        }
        enqueue(outbound)
    }

    private func enqueue(_ outbound: RenderWorkerOutboundWrite) {
        let writer: RenderWorkerWritePump
        do {
            writer = try ensureRunning(recovering: outbound)
        } catch {
            return
        }
        enqueueOnWriter(writer, outbound: outbound, generation: generation)
    }

    private func writeFailed(
        _ outbound: RenderWorkerOutboundWrite,
        generation gen: Int
    ) {
        guard gen == generation else { return }
        discardWorker()
        guard let retry = outbound.consumingRelaunch() else { return }
        enqueue(retry)
    }

    /// Arms (or extends) the hang watchdog for `seq`.
    ///
    /// Bounded, cancellable deadline (mirrors ``InterpreterClient``'s render
    /// watchdog): if the worker hasn't acked by `ackTimeout` it is hung —
    /// discard it so the next scene update relaunches a fresh one. Cancelled
    /// by the matching ack; not a poll.
    private func armAckWatchdog(for seq: UInt64) {
        pendingAckSeq = seq
        guard ackWatchdog == nil else { return } // oldest deadline stands
        ackWatchdog = Task { [weak self, ackTimeout] in
            try? await Task.sleep(for: ackTimeout)
            guard !Task.isCancelled, let self else { return }
            await self.ackDeadlineExpired()
        }
    }

    private func ackDeadlineExpired() {
        ackWatchdog = nil
        guard pendingAckSeq != nil else { return }
        pendingAckSeq = nil
        discardWorker()
    }

    private func acked(_ seq: UInt64, generation gen: Int) {
        guard gen == generation else { return }
        // A worker must acknowledge the exact scene currently guarded by the
        // watchdog. Accepting a future sequence lets a malformed or replaced
        // worker clear the deadline without ever applying the pending scene.
        guard let pending = pendingAckSeq, seq == pending else { return }
        pendingAckSeq = nil
        ackWatchdog?.cancel()
        ackWatchdog = nil
    }

    // MARK: - Worker lifecycle

    private func ensureRunning(
        recovering outbound: RenderWorkerOutboundWrite
    ) throws -> RenderWorkerWritePump {
        if let child, child.process.isRunning {
            return child.writer
        }
        return try launch(recovering: outbound)
    }

    private func launch(
        recovering outbound: RenderWorkerOutboundWrite
    ) throws -> RenderWorkerWritePump {
        generation &+= 1
        let gen = generation
        pendingAckSeq = nil
        ackWatchdog?.cancel()
        ackWatchdog = nil

        let process = Process()
        process.executableURL = executableURL
        if !arguments.isEmpty { process.arguments = arguments }
        let stdin = Pipe()
        let stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.environment = SidebarWorkerEnvironment.make(extra: extraEnvironment)

        let channel: LengthPrefixedMessageChannel
        do {
            channel = try LengthPrefixedMessageChannel(
                readFD: stdout.fileHandleForReading.fileDescriptor,
                writeFD: stdin.fileHandleForWriting.fileDescriptor
            )
        } catch {
            // Channel setup can fail before Process owns the descriptors.
            // Close every Pipe end so repeated launch failures cannot exhaust
            // the host's descriptor table.
            try? stdin.fileHandleForReading.close()
            try? stdin.fileHandleForWriting.close()
            try? stdout.fileHandleForReading.close()
            try? stdout.fileHandleForWriting.close()
            throw error
        }
        let writer = RenderWorkerWritePump(
            channel: channel,
            generation: gen,
            writeTimeout: ackTimeout
        )
        process.terminationHandler = { [weak self] _ in
            guard let self else { return }
            Task { await self.workerEnded(generation: gen) }
        }

        do {
            try process.run()
        } catch {
            // `Process.run()` may fail before the child inherits the pipes.
            // The normal post-launch close path does not run in that case.
            try? stdin.fileHandleForReading.close()
            try? stdin.fileHandleForWriting.close()
            try? stdout.fileHandleForReading.close()
            try? stdout.fileHandleForWriting.close()
            throw error
        }
        // The host owns stdin's write end and stdout's read end. Keeping the
        // other parent copies open would hide worker EOF/EPIPE from the
        // channel, so close them once the child has inherited its endpoints.
        do {
            try stdin.fileHandleForReading.close()
            try stdout.fileHandleForWriting.close()
        } catch {
            try? stdin.fileHandleForReading.close()
            try? stdout.fileHandleForWriting.close()
            RenderWorkerProcessTermination.terminate(process)
            throw error
        }
        child = RenderChild(
            process: process,
            channel: channel,
            writer: writer,
            stdin: stdin,
            stdout: stdout
        )

        // Reader thread: blocks draining framed worker messages off the
        // worker's stdout descriptor and hands each to the actor. The channel
        // is fd-backed and Sendable; FileHandle is not, so we never capture
        // it. (Same justified pattern as InterpreterClient's reader.)
        let readChannel = channel
        let reader = Thread { [weak self] in
            let decoder = JSONDecoder()
            var invalidFrameCount = 0
            while let data = readChannel.receiveMessage() {
                guard JSONFrameGuard.isBounded(data),
                      let message = try? decoder.decode(RenderWorkerOutbound.self, from: data),
                      message.isWithinSecurityLimits() else {
                    invalidFrameCount += 1
                    if invalidFrameCount >= JSONFrameGuard.maximumConsecutiveInvalidFrames {
                        Task { [weak self] in
                            await self?.protocolViolation(generation: gen)
                        }
                        break
                    }
                    continue
                }
                invalidFrameCount = 0
                Task { [weak self] in
                    guard let self else { return }
                    await self.deliver(message, generation: gen)
                }
            }
            Task { [weak self] in
                guard let self else { return }
                await self.workerEnded(generation: gen)
            }
        }
        reader.stackSize = 1 << 20
        reader.name = "cmux-sidebar-render-reader"
        reader.start()

        // Replay the current state so a respawned worker rebuilds the sidebar
        // without the host having to notice the crash.
        if let lastGeometry,
           let replay = RenderWorkerOutboundWrite(
               message: .resize(lastGeometry),
               remainingRelaunches: 0,
               ackSequence: nil
           ) {
            enqueueOnWriter(
                writer,
                outbound: replay,
                generation: gen,
                failureOutbound: outbound
            )
        }
        if let lastScene,
           let replay = RenderWorkerOutboundWrite(
               message: .scene(lastScene),
               remainingRelaunches: 0,
               ackSequence: lastScene.seq
           ) {
            enqueueOnWriter(
                writer,
                outbound: replay,
                generation: gen,
                failureOutbound: outbound
            )
        }

        return writer
    }

    private func enqueueOnWriter(
        _ writer: RenderWorkerWritePump,
        outbound: RenderWorkerOutboundWrite,
        generation gen: Int,
        failureOutbound: RenderWorkerOutboundWrite? = nil
    ) {
        let failureOutbound = failureOutbound ?? outbound
        let accepted = writer.enqueue(outbound) { [weak self] in
            guard let self else { return }
            Task {
                await self.writeFailed(failureOutbound, generation: gen)
            }
        }
        if accepted, let ackSequence = outbound.ackSequence {
            armAckWatchdog(for: ackSequence)
        }
    }

    private func deliver(_ message: RenderWorkerOutbound, generation gen: Int) {
        guard gen == generation else { return } // ignore a superseded worker
        guard message.isWithinSecurityLimits() else { return }
        switch message {
        case let .context(contextId):
            currentContextId = contextId
            Task { @MainActor [contextCache] in contextCache.contextId = contextId }
            broadcast(.context(contextId))
        case let .ack(seq):
            acked(seq, generation: gen)
        case let .action(action):
            broadcast(.action(action))
        }
    }

    private func protocolViolation(generation gen: Int) {
        guard gen == generation else { return }
        discardWorker()
    }

    /// Terminates the current worker and forgets it, so the next send
    /// relaunches a fresh one. The old worker's reader/termination handler
    /// run under its now-stale generation and no-op.
    private func discardWorker() {
        generation &+= 1
        if let doomed = child {
            doomed.writer.cancel()
            try? doomed.stdin.fileHandleForWriting.close()
            // Wake a reader blocked in receiveMessage while the terminated
            // worker is being reaped. The generation guard ignores its EOF.
            try? doomed.stdout.fileHandleForReading.close()
            RenderWorkerProcessTermination.terminate(doomed.process)
        }
        child = nil
        ackWatchdog?.cancel()
        ackWatchdog = nil
        pendingAckSeq = nil
        currentContextId = nil // the layer died with the worker
        Task { @MainActor [contextCache] in contextCache.contextId = nil }
    }

    private func workerEnded(generation gen: Int) {
        guard gen == generation else { return }
        child?.writer.cancel()
        if let stdin = child?.stdin {
            try? stdin.fileHandleForWriting.close()
        }
        if let stdout = child?.stdout {
            try? stdout.fileHandleForReading.close()
        }
        child = nil
        ackWatchdog?.cancel()
        ackWatchdog = nil
        pendingAckSeq = nil
        currentContextId = nil // the layer died with the worker
        Task { @MainActor [contextCache] in contextCache.contextId = nil }
    }
}

/// A running render worker process and the channel/pipes that feed it. Held
/// only by the ``RenderWorkerClient`` actor, so its non-`Sendable` members are
/// safe. (Named distinctly from ``InterpreterClient``'s file-private `Child`.)
private struct RenderChild {
    let process: Process
    let channel: LengthPrefixedMessageChannel
    let writer: RenderWorkerWritePump
    let stdin: Pipe
    let stdout: Pipe
}
