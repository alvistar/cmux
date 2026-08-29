import Foundation

/// Accumulates the messages of one parse call and routes tool results to
/// the right place: in-batch messages are completed in place, messages from
/// earlier calls are re-emitted as updates.
struct TranscriptBatchAssembler {
    private var messages: [ChatMessage] = []
    private var updatedMessages: [ChatMessage] = []
    private var artifactReferences: [ChatArtifactTranscriptReference] = []
    private var pending: [String: [ChatMessage]]
    private var pendingMessageCount: Int
    private var batchIndexByMessageID: [String: Int] = [:]
    private let budget: TranscriptTextBudget

    /// Upper bound on tool invocations carried across parse calls awaiting a
    /// result. A `tool_use` whose `tool_result` never arrives (interrupted or
    /// crashed tool, malformed result line) would otherwise accumulate in
    /// `pending` for the life of the tailer. Capping to the most-recent N (by
    /// seq) bounds the carried state; dropping the oldest unresolved calls only
    /// means an extremely-late result (>N tool calls later) won't back-patch.
    static let maxPendingToolUses = 256
    /// Maximum bytes in one transcript tool-call identifier retained across
    /// parse calls. IDs are input data and are used as dictionary keys.
    static let maxPendingToolIDBytes = 256
    /// One call normally emits one card, or a small group of question cards.
    /// A malformed line must not append an unbounded number of copies under
    /// one key.
    static let maxPendingMessagesPerToolUse = 32
    /// Aggregate message cap across carried calls. This is separate from the
    /// key cap because one key can legitimately contain multiple cards.
    static let maxPendingMessages = 1_024
    /// Do not inspect an attacker-sized externally supplied state dictionary
    /// without a finite work bound. Parser-produced state is far below this.
    private static let maxPendingInputKeys = 4_096

    /// Creates an assembler seeded with carried-over pending tool uses.
    ///
    /// - Parameters:
    ///   - state: The carry-over state from the previous parse call.
    ///   - budget: The text budget applied to completed outputs.
    init(state: ChatTranscriptParseState, budget: TranscriptTextBudget) {
        let boundedPending = Self.bounded(state.pendingToolUses)
        self.pending = boundedPending
        self.pendingMessageCount = boundedPending.values.reduce(into: 0) { total, messages in
            total = min(Self.maxPendingMessages, total + messages.count)
        }
        self.budget = budget
    }

    /// Appends a newly parsed message, optionally registering it as a tool
    /// invocation awaiting its result.
    ///
    /// - Parameters:
    ///   - message: The message to append.
    ///   - pendingKey: The tool call identifier to pair a later result by,
    ///     or `nil` for messages that never receive results.
    mutating func append(_ message: ChatMessage, pendingKey: String? = nil) {
        if let pendingKey {
            // A single tool call can register multiple messages (a
            // multi-question AskUserQuestion emits one card per question);
            // its result must resolve all of them, so group by call id.
            guard pendingKey.utf8.count <= Self.maxPendingToolIDBytes,
                  !pendingKey.isEmpty,
                  !pendingKey.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
                  pendingMessageCount < Self.maxPendingMessages else {
                messages.append(message)
                return
            }
            let existingCount = pending[pendingKey]?.count ?? 0
            guard existingCount < Self.maxPendingMessagesPerToolUse else {
                messages.append(message)
                return
            }
            pending[pendingKey, default: []].append(message)
            pendingMessageCount += 1
            batchIndexByMessageID[message.id] = messages.count
        }
        messages.append(message)
    }

    /// Appends paths captured from raw transcript text or artifacts-only rows.
    ///
    /// - Parameters:
    ///   - paths: Path tokens in display order.
    ///   - provenance: Provenance established by the originating channel.
    ///   - seq: Sequence of the containing transcript line.
    mutating func appendArtifactReferences(
        paths: [String],
        provenance: ChatArtifactProvenance = .referenced,
        seq: Int
    ) {
        guard artifactReferences.count < ChatArtifactSecurityLimits.maxReferencesPerBatch else {
            return
        }
        let remaining = ChatArtifactSecurityLimits.maxReferencesPerBatch - artifactReferences.count
        for path in paths.prefix(remaining) {
            guard path.utf8.count <= ChatArtifactSecurityLimits.maxPathBytes,
                  !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
                continue
            }
            artifactReferences.append(
                ChatArtifactTranscriptReference(path: path, provenance: provenance, seq: seq)
            )
        }
    }

    /// Pairs a tool result with its pending invocation, if registered.
    ///
    /// - Parameters:
    ///   - key: The tool call identifier from the result line.
    ///   - completion: The observed result.
    mutating func resolve(key: String, completion: TranscriptToolCompletion) {
        guard let pendingMessages = pending.removeValue(forKey: key) else { return }
        pendingMessageCount = max(0, pendingMessageCount - pendingMessages.count)
        // Apply to every message registered under this call id. For
        // questions, `completion.applied` resolves each by its own prompt,
        // so multi-question cards each get their correct answer.
        for pendingMessage in pendingMessages {
            guard let completed = completion.applied(to: pendingMessage, budget: budget) else {
                continue
            }
            if let index = batchIndexByMessageID[completed.id] {
                messages[index] = completed
            } else {
                updatedMessages.append(completed)
            }
        }
    }

    /// Finalizes the batch into a parse result.
    ///
    /// - Parameter lastTimestamp: The last timestamp seen, carried forward.
    /// - Returns: The assembled parse result.
    func result(lastTimestamp: Date?) -> ChatTranscriptParseResult {
        ChatTranscriptParseResult(
            messages: messages,
            updatedMessages: updatedMessages,
            artifactReferences: artifactReferences,
            state: ChatTranscriptParseState(
                pendingToolUses: Self.bounded(pending),
                lastTimestamp: lastTimestamp
            )
        )
    }

    /// Caps carried pending tool uses to the most-recent ``maxPendingToolUses``
    /// by their newest message seq, evicting the oldest unresolved calls.
    private static func bounded(_ pending: [String: [ChatMessage]]) -> [String: [ChatMessage]] {
        var sanitized: [String: [ChatMessage]] = [:]
        sanitized.reserveCapacity(min(pending.count, maxPendingToolUses))
        var inspected = 0
        for (key, messages) in pending {
            inspected += 1
            guard inspected <= maxPendingInputKeys else { break }
            guard !key.isEmpty,
                  key.utf8.count <= maxPendingToolIDBytes,
                  !key.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
                continue
            }
            let boundedMessages = Array(messages.prefix(maxPendingMessagesPerToolUse))
            guard !boundedMessages.isEmpty else { continue }
            sanitized[key] = boundedMessages
        }
        let newestFirst = sanitized.sorted { lhs, rhs in
            (lhs.value.map(\.seq).max() ?? 0) > (rhs.value.map(\.seq).max() ?? 0)
        }
        var result: [String: [ChatMessage]] = [:]
        result.reserveCapacity(min(newestFirst.count, maxPendingToolUses))
        var remainingMessages = maxPendingMessages
        for (key, messages) in newestFirst {
            guard result.count < maxPendingToolUses, remainingMessages > 0 else { break }
            let retained = messages.count <= remainingMessages
                ? messages
                : Array(messages.suffix(remainingMessages))
            guard !retained.isEmpty else { continue }
            result[key] = retained
            remainingMessages -= retained.count
        }
        return result
    }
}
