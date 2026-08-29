internal import Dispatch
public import Foundation
internal import Darwin
internal import os

/// Bridges one non-blocking control-socket descriptor into an async line
/// reader. The descriptor is never closed by this type; its connection owner
/// retains that responsibility.
///
/// The read source is the sanctioned low-level socket-I/O bridge. It drains
/// until `EAGAIN`, finishes on EOF/error, and cancels itself on termination so
/// an EOF-ready descriptor cannot spin forever in a kqueue/Dispatch event loop.
/// One task must own the reader; concurrent calls to ``nextLine`` are invalid.
// @unchecked Sendable is safe because one connection task owns the mutable
// parser; DispatchSource callbacks publish only immutable Data chunks through
// the AsyncStream continuation.
public final class ControlClientAsyncLineReader: @unchecked Sendable {
    /// Absolute cap for an unterminated line. The request parser applies the
    /// same bound to v2 JSON, and keeping the transport cap no larger prevents
    /// an authenticated peer from retaining extra bytes before parsing.
    public static let maximumBufferedBytes = 8 * 1024 * 1024

    /// Owns every event source that can keep a connection alive. Finishing an
    /// AsyncStream does not stop its producer, so all termination paths must
    /// cancel the read, revocation, and idle-timer sources as one operation.
    /// The lock serializes timer rescheduling with termination.
    private final class TerminationBox: @unchecked Sendable {
        private let lock = NSLock()
        private var terminated = false
        private var readSource: (any DispatchSourceRead)?
        private var revocationSource: (any DispatchSourceRead)?
        private var idleReadTimer: (any DispatchSourceTimer)?
        private var continuation: AsyncStream<Data>.Continuation?

        func install(
            readSource: any DispatchSourceRead,
            revocationSource: (any DispatchSourceRead)?,
            idleReadTimer: (any DispatchSourceTimer)?,
            continuation: AsyncStream<Data>.Continuation
        ) {
            lock.lock()
            guard !terminated else {
                lock.unlock()
                readSource.cancel()
                revocationSource?.cancel()
                idleReadTimer?.cancel()
                continuation.finish()
                return
            }
            self.readSource = readSource
            self.revocationSource = revocationSource
            self.idleReadTimer = idleReadTimer
            self.continuation = continuation
            // Activate while the termination lock is held. Otherwise a
            // revocation or stream cancellation can call `terminate()` after
            // installation but before activation, leaving a canceled source
            // to be activated later and creating a stale read callback.
            readSource.activate()
            revocationSource?.activate()
            idleReadTimer?.activate()
            lock.unlock()
        }

        func scheduleIdleReadDeadline(_ deadline: DispatchTime) {
            lock.lock()
            guard !terminated, let idleReadTimer else {
                lock.unlock()
                return
            }
            idleReadTimer.schedule(deadline: deadline, repeating: .never)
            lock.unlock()
        }

        func terminate() {
            lock.lock()
            guard !terminated else {
                lock.unlock()
                return
            }
            terminated = true
            let readSource = self.readSource
            let revocationSource = self.revocationSource
            let idleReadTimer = self.idleReadTimer
            let continuation = self.continuation
            self.readSource = nil
            self.revocationSource = nil
            self.idleReadTimer = nil
            self.continuation = nil
            lock.unlock()

            readSource?.cancel()
            revocationSource?.cancel()
            idleReadTimer?.cancel()
            continuation?.finish()
        }
    }

    /// The authorization deadline and byte counter are touched by the
    /// connection task and by `clearLimits()`/the deadline task. Keep the
    /// transition atomic so a concurrent authorization update cannot reset a
    /// counter halfway through a chunk and bypass the preauthorization cap.
    private struct LimitState: Sendable {
        var limits: ControlClientLineReadLimits?
        var bytesRead = 0
        var deadlineUptimeNanoseconds: UInt64?
    }

    private let socket: Int32
    private var iterator: AsyncStream<Data>.Iterator
    private let termination: TerminationBox
    private var pendingBytes: [UInt8] = []
    private var pendingStartIndex = 0
    private var newlineSearchIndex = 0
    private var deadlineTask: Task<Void, Never>? = nil
    private let monotonicNowNanoseconds: @Sendable () -> UInt64
    private let maximumBufferedBytes: Int
    private let limitState: OSAllocatedUnfairLock<LimitState>

    /// Creates an async reader over a non-blocking descriptor.
    ///
    /// - Parameters:
    ///   - socket: The accepted descriptor. It is changed to `O_NONBLOCK`.
    ///   - initialLimits: Optional preauthorization byte/deadline limits.
    ///   - authorizationRevocationSignal: Signal that finishes an idle read.
    ///   - maximumBufferedBytes: Defensive cap for one connection's pending
    ///     input bytes after framing.
    ///   - monotonicNowNanoseconds: Injectable monotonic clock for tests.
    public init(
        socket: Int32,
        initialLimits: ControlClientLineReadLimits? = nil,
        authorizationRevocationSignal: SocketAuthorizationRevocationSignal? = nil,
        maximumBufferedBytes: Int = 8 * 1024 * 1024,
        monotonicNowNanoseconds: (@Sendable () -> UInt64)? = nil
    ) {
        self.socket = socket
        self.maximumBufferedBytes = min(
            max(1, maximumBufferedBytes),
            Self.maximumBufferedBytes
        )
        self.limitState = OSAllocatedUnfairLock(
            initialState: LimitState(limits: initialLimits)
        )
        self.monotonicNowNanoseconds = monotonicNowNanoseconds ?? {
            DispatchTime.now().uptimeNanoseconds
        }
        // A blocking descriptor would let the DispatchSource callback park a
        // utility thread in `read(2)`, which defeats the connection deadline
        // and lets one peer consume a thread indefinitely. Keep the result
        // and fail closed below if a caller supplies a descriptor that cannot
        // be configured.
        let nonBlockingConfigured = Self.makeNonBlocking(socket) == nil

        // A command connection is FIFO and bounded. If a client pipelines
        // more than this many chunks while a prior command is executing, fail
        // closed instead of allowing an unbounded AsyncStream buffer to grow.
        let stream = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingOldest(128))
        let streamContinuation = stream.continuation
        iterator = stream.stream.makeAsyncIterator()

        let termination = TerminationBox()
        let readSource = DispatchSource.makeReadSource(
            fileDescriptor: socket,
            queue: DispatchQueue.global(qos: .utility)
        )
        readSource.setEventHandler { [streamContinuation, termination, nonBlockingConfigured] in
            guard nonBlockingConfigured else {
                termination.terminate()
                return
            }
            Self.drain(
                socket: socket,
                continuation: streamContinuation,
                termination: termination
            )
        }
        readSource.setCancelHandler { [streamContinuation] in
            streamContinuation.finish()
        }

        let idleReadTimer = Self.makeIdleReadTimer(
            socket: socket,
            termination: termination
        )

        let revocationSource: (any DispatchSourceRead)?
        if let signalDescriptor = authorizationRevocationSignal?.readFileDescriptor,
           signalDescriptor >= 0 {
            let duplicate = dup(signalDescriptor)
            if duplicate < 0 {
                revocationSource = nil
            } else {
                _ = fcntl(duplicate, F_SETFD, FD_CLOEXEC)
                let revocation = DispatchSource.makeReadSource(
                    fileDescriptor: duplicate,
                    queue: DispatchQueue.global(qos: .utility)
                )
                revocation.setEventHandler { [termination] in
                    termination.terminate()
                }
                revocation.setCancelHandler {
                    close(duplicate)
                }
                revocationSource = revocation
            }
        } else {
            revocationSource = nil
        }

        termination.install(
            readSource: readSource,
            revocationSource: revocationSource,
            idleReadTimer: idleReadTimer,
            continuation: streamContinuation
        )
        self.termination = termination
        if !nonBlockingConfigured {
            // `install` activates the sources under its lock. Terminate them
            // immediately so `nextLine()` observes EOF without ever reading a
            // descriptor whose mode is unknown.
            termination.terminate()
        }

        if let initialLimits {
            let milliseconds = UInt64(clamping: max(0, initialLimits.timeoutMilliseconds))
            let (duration, overflowed) = milliseconds.multipliedReportingOverflow(by: 1_000_000)
            let now = self.monotonicNowNanoseconds()
            let (deadline, additionOverflowed) = now.addingReportingOverflow(duration)
            limitState.withLock {
                $0.deadlineUptimeNanoseconds = overflowed || additionOverflowed ? .max : deadline
            }
            if !overflowed {
                deadlineTask = Task { [weak self] in
                    do {
                        try await Task.sleep(nanoseconds: duration)
                    } catch {
                        return
                    }
                    guard let self,
                          self.limitState.withLock({ $0.limits != nil }) else { return }
                    self.termination.terminate()
                }
            }
        }

    }

    deinit {
        deadlineTask?.cancel()
        termination.terminate()
    }

    /// Removes preauthorization limits after the peer proves authorization.
    public func clearLimits() {
        limitState.withLock {
            $0.limits = nil
            $0.bytesRead = 0
            $0.deadlineUptimeNanoseconds = nil
        }
        deadlineTask?.cancel()
        deadlineTask = nil
    }

    /// Returns the next newline-terminated UTF-8 line, or `nil` on EOF,
    /// revocation, timeout, cancellation, or a malformed/oversized stream.
    /// Bare `\n` framing and the legacy CRLF behavior are preserved.
    public func nextLine(
        shouldContinueReading: @Sendable @escaping () -> Bool
    ) async -> String? {
        while !Task.isCancelled {
            guard deadlineHasNotExpired, shouldContinueReading() else {
                termination.terminate()
                return nil
            }

            if let newlineIndex = nextBareNewlineIndex() {
                let decoded = String(
                    bytes: pendingBytes[pendingStartIndex..<newlineIndex],
                    encoding: .utf8
                )
                pendingStartIndex = newlineIndex + 1
                newlineSearchIndex = pendingStartIndex
                compactPendingBytesIfNeeded()
                // Invalid UTF-8 lines are dropped exactly like the blocking
                // reader, without discarding subsequent framed lines.
                if let decoded { return decoded }
                continue
            }

            scheduleIdleReadDeadline()
            let nextChunk = await withTaskCancellationHandler {
                await iterator.next()
            } onCancel: {
                termination.terminate()
            }
            if nextChunk != nil {
                termination.scheduleIdleReadDeadline(.distantFuture)
            }
            guard let chunk = nextChunk else {
                termination.terminate()
                return nil
            }
            guard !chunk.isEmpty else { continue }
            let acceptedChunk = limitState.withLock { state -> Bool in
                guard let limits = state.limits else { return true }
                let (total, overflowed) = state.bytesRead.addingReportingOverflow(chunk.count)
                guard !overflowed, total <= limits.maximumBytes else { return false }
                state.bytesRead = total
                return true
            }
            guard acceptedChunk else {
                termination.terminate()
                return nil
            }
            pendingBytes.append(contentsOf: chunk)
            guard pendingBytes.count - pendingStartIndex <= maximumBufferedBytes else {
                termination.terminate()
                return nil
            }
        }
        termination.terminate()
        return nil
    }

    /// Explicitly terminates the reader's event sources.
    public func cancel() {
        termination.terminate()
    }

    private var deadlineHasNotExpired: Bool {
        limitState.withLock { state in
            guard let deadline = state.deadlineUptimeNanoseconds else { return true }
            return monotonicNowNanoseconds() < deadline
        }
    }

    private func nextBareNewlineIndex() -> Int? {
        while newlineSearchIndex < pendingBytes.count {
            let index = newlineSearchIndex
            newlineSearchIndex += 1
            guard pendingBytes[index] == 0x0A else { continue }
            if index > pendingStartIndex, pendingBytes[index - 1] == 0x0D {
                continue
            }
            return index
        }
        return nil
    }

    private func compactPendingBytesIfNeeded() {
        guard pendingStartIndex > 0 else { return }
        if pendingStartIndex == pendingBytes.count {
            pendingBytes.removeAll(keepingCapacity: true)
            pendingStartIndex = 0
            newlineSearchIndex = 0
            return
        }
        guard pendingStartIndex >= 4096,
              pendingStartIndex >= pendingBytes.count / 2 else { return }
        pendingBytes.removeFirst(pendingStartIndex)
        newlineSearchIndex -= pendingStartIndex
        pendingStartIndex = 0
    }

    private static func makeNonBlocking(_ socket: Int32) -> Int32? {
        let flags = fcntl(socket, F_GETFL, 0)
        guard flags >= 0 else { return errno }
        guard fcntl(socket, F_SETFL, flags | O_NONBLOCK) >= 0 else { return errno }
        return nil
    }

    private static func makeIdleReadTimer(
        socket: Int32,
        termination: TerminationBox
    ) -> (any DispatchSourceTimer)? {
        var timeout = timeval()
        var length = socklen_t(MemoryLayout<timeval>.size)
        guard getsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &timeout, &length) == 0,
              timeout.tv_sec > 0 || timeout.tv_usec > 0 else {
            return nil
        }
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.setEventHandler {
            termination.terminate()
        }
        return timer
    }

    private func scheduleIdleReadDeadline() {
        guard let timeoutNanoseconds = socketReceiveTimeoutNanoseconds else { return }
        termination.scheduleIdleReadDeadline(
            .now() + .nanoseconds(Int(clamping: timeoutNanoseconds))
        )
    }

    private var socketReceiveTimeoutNanoseconds: UInt64? {
        var timeout = timeval()
        var length = socklen_t(MemoryLayout<timeval>.size)
        guard getsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &timeout, &length) == 0,
              timeout.tv_sec >= 0,
              timeout.tv_usec >= 0 else { return nil }
        let seconds = UInt64(timeout.tv_sec)
        let micros = UInt64(timeout.tv_usec)
        let (secondsNanos, secondsOverflowed) = seconds.multipliedReportingOverflow(by: 1_000_000_000)
        let (microsNanos, microsOverflowed) = micros.multipliedReportingOverflow(by: 1_000)
        let (total, additionOverflowed) = secondsNanos.addingReportingOverflow(microsNanos)
        return secondsOverflowed || microsOverflowed || additionOverflowed ? .max : total
    }

    private static func drain(
        socket: Int32,
        continuation: AsyncStream<Data>.Continuation,
        termination: TerminationBox
    ) {
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = buffer.withUnsafeMutableBytes { rawBuffer in
                read(socket, rawBuffer.baseAddress, rawBuffer.count)
            }
            if count > 0 {
                if case .dropped = continuation.yield(Data(buffer[0..<count])) {
                    termination.terminate()
                    return
                }
                continue
            }
            if count == 0 {
                termination.terminate()
                return
            }
            if errno == EINTR { continue }
            if errno == EAGAIN || errno == EWOULDBLOCK { return }
            termination.terminate()
            return
        }
    }
}

/// Asynchronously writes one connection's responses without parking a thread
/// when a client applies backpressure. One writer task owns the instance.
// @unchecked Sendable is safe because one connection task performs all writes;
// the one-shot writable source communicates only through its continuation.
public final class ControlClientAsyncWriter: @unchecked Sendable {
    private final class WritableWaitState: @unchecked Sendable {
        private let lock = NSLock()
        private var completed = false
        private var continuation: CheckedContinuation<Bool, Never>?
        private var writeSource: (any DispatchSourceWrite)?
        private var timeoutSource: (any DispatchSourceTimer)?

        /// Installs both one-shot sources. Cancellation can race this method,
        /// so a wait canceled before installation resumes its continuation
        /// here and cancels the newly-created sources immediately.
        func install(
            continuation: CheckedContinuation<Bool, Never>,
            writeSource: any DispatchSourceWrite,
            timeoutSource: any DispatchSourceTimer,
            timeoutNanoseconds: UInt64
        ) {
            lock.lock()
            guard !completed else {
                lock.unlock()
                writeSource.cancel()
                timeoutSource.cancel()
                continuation.resume(returning: false)
                return
            }
            self.continuation = continuation
            self.writeSource = writeSource
            self.timeoutSource = timeoutSource
            let interval = Int(min(max(1, timeoutNanoseconds), UInt64(Int.max)))
            timeoutSource.schedule(
                deadline: .now() + .nanoseconds(interval),
                repeating: .never
            )
            writeSource.activate()
            timeoutSource.activate()
            // Keep installation and activation under the same lock as the
            // cancellation check. This prevents a cancellation callback from
            // canceling a source between the check and activate(), which can
            // otherwise leave a dispatch source in an invalid lifecycle.
            lock.unlock()
        }

        /// Completes a wait exactly once and tears down both sources. Source
        /// cancel handlers are deliberately empty, so this method is the only
        /// continuation-resumption path.
        func finish(_ result: Bool) {
            lock.lock()
            guard !completed else {
                lock.unlock()
                return
            }
            completed = true
            let continuation = self.continuation
            self.continuation = nil
            let writeSource = self.writeSource
            self.writeSource = nil
            let timeoutSource = self.timeoutSource
            self.timeoutSource = nil
            lock.unlock()

            writeSource?.cancel()
            timeoutSource?.cancel()
            continuation?.resume(returning: result)
        }
    }

    private let socket: Int32
    /// Overall time allowed for one response write. This is an absolute
    /// budget, not a per-EAGAIN retry delay, so a slow reader cannot keep a
    /// connection alive by accepting one byte before every retry deadline.
    private let writableWaitTimeoutNanoseconds: UInt64
    /// Whether the descriptor accepted the non-blocking configuration. A
    /// failed `fcntl` must not leave `writeAll` on a potentially blocking fd.
    private let nonBlockingConfigured: Bool
    /// `write(2)` on a socket can raise a process-wide SIGPIPE after the peer
    /// closes. Accepted sockets are configured by the server, but this public
    /// writer also accepts descriptors from tests and other callers. Keep the
    /// invariant local to the writer and fail closed if it cannot be set.
    private let signalSafe: Bool

    /// Default overall response-write deadline.
    public static let defaultWritableWaitTimeoutNanoseconds: UInt64 = 5_000_000_000
    /// Absolute ceiling for a caller-provided response-write deadline.
    public static let maximumWritableWaitTimeoutNanoseconds: UInt64 = 60_000_000_000

    /// Creates a writer over a non-blocking descriptor.
    public init(
        socket: Int32,
        writableWaitTimeoutNanoseconds: UInt64 = ControlClientAsyncWriter.defaultWritableWaitTimeoutNanoseconds
    ) {
        self.socket = socket
        self.writableWaitTimeoutNanoseconds = min(
            max(1, writableWaitTimeoutNanoseconds),
            Self.maximumWritableWaitTimeoutNanoseconds
        )
        self.signalSafe = Self.configureNoSigPipe(socket)
        self.nonBlockingConfigured = Self.makeNonBlocking(socket) == nil
    }

    /// Writes all bytes, suspending on `EAGAIN`; returns false after EOF,
    /// cancellation, deadline expiry, or a non-retryable write error.
    public func writeAll(_ data: Data) async -> Bool {
        // This writer is used for one-line control responses. Keep the public
        // transport API bounded too, so a future caller cannot bypass the
        // response encoder and retain or stream an attacker-sized payload.
        guard signalSafe, nonBlockingConfigured,
              data.count <= ControlJSONGuard.maximumBytes else { return false }
        var offset = 0
        let now = DispatchTime.now().uptimeNanoseconds
        let (deadline, deadlineOverflowed) = now.addingReportingOverflow(
            writableWaitTimeoutNanoseconds
        )
        let writeDeadline = deadlineOverflowed ? UInt64.max : deadline
        while offset < data.count, !Task.isCancelled {
            let written = data.withUnsafeBytes { rawBuffer -> Int in
                guard let baseAddress = rawBuffer.baseAddress else { return 0 }
                return Darwin.write(
                    socket,
                    baseAddress.advanced(by: offset),
                    rawBuffer.count - offset
                )
            }
            if written > 0 {
                offset += written
                continue
            }
            if written < 0, errno == EINTR { continue }
            if written < 0, errno == EAGAIN || errno == EWOULDBLOCK {
                let current = DispatchTime.now().uptimeNanoseconds
                guard current < writeDeadline else { return false }
                guard await waitForWritable(timeoutNanoseconds: writeDeadline - current) else {
                    return false
                }
                continue
            }
            return false
        }
        return offset == data.count
    }

    /// Cancels future write notifications.
    public func cancel() {
        // Each would-block wait owns one-shot sources and observes task
        // cancellation. There is no persistent writable source to suspend.
    }

    private static func makeNonBlocking(_ socket: Int32) -> Int32? {
        let flags = fcntl(socket, F_GETFL, 0)
        guard flags >= 0 else { return errno }
        guard fcntl(socket, F_SETFL, flags | O_NONBLOCK) >= 0 else { return errno }
        return nil
    }

    private static func configureNoSigPipe(_ socket: Int32) -> Bool {
#if os(macOS)
        var noSigPipe: Int32 = 1
        return withUnsafePointer(to: &noSigPipe) { pointer in
            setsockopt(
                socket,
                SOL_SOCKET,
                SO_NOSIGPIPE,
                pointer,
                socklen_t(MemoryLayout<Int32>.size)
            ) == 0
        }
#else
        _ = socket
        return true
#endif
    }

    private func waitForWritable(timeoutNanoseconds: UInt64) async -> Bool {
        guard timeoutNanoseconds > 0 else { return false }
        let state = WritableWaitState()
        return await withTaskCancellationHandler(operation: {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                let writeSource = DispatchSource.makeWriteSource(
                    fileDescriptor: socket,
                    queue: DispatchQueue.global(qos: .utility)
                )
                let timeoutSource = DispatchSource.makeTimerSource(
                    queue: DispatchQueue.global(qos: .utility)
                )
                writeSource.setEventHandler { [state] in
                    state.finish(true)
                }
                writeSource.setCancelHandler {}
                timeoutSource.setEventHandler { [state] in
                    state.finish(false)
                }
                timeoutSource.setCancelHandler {}
                state.install(
                    continuation: continuation,
                    writeSource: writeSource,
                    timeoutSource: timeoutSource,
                    timeoutNanoseconds: timeoutNanoseconds
                )
            }
        }, onCancel: {
            state.finish(false)
        })
    }
}
