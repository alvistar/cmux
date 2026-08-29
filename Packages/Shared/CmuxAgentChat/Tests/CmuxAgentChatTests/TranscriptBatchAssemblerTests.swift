import Foundation
import Testing

@testable import CmuxAgentChat

@Suite struct TranscriptBatchAssemblerTests {
    private static func toolUse(seq: Int) -> ChatMessage {
        ChatMessage(
            id: "m\(seq)",
            seq: seq,
            role: .agent,
            timestamp: Date(timeIntervalSince1970: 1_781_000_000 + Double(seq)),
            kind: .toolUse(ChatToolUse(toolName: "Read", summary: "s\(seq)", status: .running))
        )
    }

    @Test("unresolved pending tool uses are bounded to the newest maxPendingToolUses")
    func pendingToolUsesBounded() {
        var assembler = TranscriptBatchAssembler(
            state: ChatTranscriptParseState(),
            budget: TranscriptTextBudget()
        )
        // Register more tool invocations than the cap, none ever resolved.
        let total = TranscriptBatchAssembler.maxPendingToolUses + 50
        for i in 0..<total {
            assembler.append(Self.toolUse(seq: i), pendingKey: "call-\(i)")
        }
        let state = assembler.result(lastTimestamp: nil).state
        // The carried state is capped, keeping the newest (highest-seq) calls
        // and evicting the oldest, instead of growing without bound.
        #expect(state.pendingToolUses.count == TranscriptBatchAssembler.maxPendingToolUses)
        #expect(state.pendingToolUses["call-\(total - 1)"] != nil)
        #expect(state.pendingToolUses["call-0"] == nil)
    }

    @Test("pending tool uses under the cap are all retained")
    func pendingUnderCapRetained() {
        var assembler = TranscriptBatchAssembler(
            state: ChatTranscriptParseState(),
            budget: TranscriptTextBudget()
        )
        for i in 0..<10 {
            assembler.append(Self.toolUse(seq: i), pendingKey: "call-\(i)")
        }
        let state = assembler.result(lastTimestamp: nil).state
        #expect(state.pendingToolUses.count == 10)
    }

    @Test("oversized or control-bearing tool ids are not carried")
    func unsafeToolIDsAreDroppedFromPendingState() {
        var assembler = TranscriptBatchAssembler(
            state: ChatTranscriptParseState(),
            budget: TranscriptTextBudget()
        )
        assembler.append(
            Self.toolUse(seq: 1),
            pendingKey: String(repeating: "x", count: TranscriptBatchAssembler.maxPendingToolIDBytes + 1)
        )
        assembler.append(Self.toolUse(seq: 2), pendingKey: "ok\u{0}id")

        #expect(assembler.result(lastTimestamp: nil).state.pendingToolUses.isEmpty)
    }

    @Test("one tool id and the carried state have message caps")
    func pendingMessagesAreBounded() {
        var assembler = TranscriptBatchAssembler(
            state: ChatTranscriptParseState(),
            budget: TranscriptTextBudget()
        )
        for index in 0..<(TranscriptBatchAssembler.maxPendingMessagesPerToolUse + 10) {
            assembler.append(Self.toolUse(seq: index), pendingKey: "same")
        }
        let state = assembler.result(lastTimestamp: nil).state
        #expect(state.pendingToolUses["same"]?.count == TranscriptBatchAssembler.maxPendingMessagesPerToolUse)

        let seedMessages = (0..<TranscriptBatchAssembler.maxPendingMessagesPerToolUse).map(Self.toolUse)
        let seeded = ChatTranscriptParseState(
            pendingToolUses: [
                "a": seedMessages,
                "b": seedMessages,
            ]
        )
        let seededAssembler = TranscriptBatchAssembler(state: seeded, budget: TranscriptTextBudget())
        let seededState = seededAssembler.result(lastTimestamp: nil).state
        let retainedCount = seededState.pendingToolUses.values.reduce(0) { $0 + $1.count }
        #expect(retainedCount <= TranscriptBatchAssembler.maxPendingMessages)
    }
}
