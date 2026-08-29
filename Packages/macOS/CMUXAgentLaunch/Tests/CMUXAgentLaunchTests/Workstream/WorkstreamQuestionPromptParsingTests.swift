import Foundation
import Testing
@testable import CMUXAgentLaunch

@Suite
struct WorkstreamQuestionPromptParsingTests {
    @Test("parses nested questions with rich options")
    func parsesNestedQuestions() throws {
        let parsed = WorkstreamQuestionPrompt.parse(toolInputJSON: #"""
        {
          "questions": [{
            "id": "q-choice",
            "header": "Approach",
            "question": "Which one?",
            "multiSelect": true,
            "options": [{"id":"fast","label":"Fast","description":"Ship now"}]
          }]
        }
        """#)

        let question = try #require(parsed.first)
        #expect(question.id == "q-choice")
        #expect(question.header == "Approach")
        #expect(question.prompt == "Which one?")
        #expect(question.multiSelect)
        #expect(question.options == [.init(id: "fast", label: "Fast", description: "Ship now")])
    }

    @Test("parses flat questions and defaults multi-select to false")
    func parsesFlatQuestion() throws {
        let parsed = WorkstreamQuestionPrompt.parse(toolInputJSON: #"""
        {
          "prompt": "Choose",
          "options": ["Alpha", "Beta"]
        }
        """#)

        let question = try #require(parsed.first)
        #expect(question.id == "q0")
        #expect(question.prompt == "Choose")
        #expect(!question.multiSelect)
        #expect(question.options == [
            .init(id: "opt0", label: "Alpha"),
            .init(id: "opt1", label: "Beta"),
        ])
    }

    @Test("caps question and option collections and rejects control text")
    func boundsQuestionCollections() throws {
        let questions = (0..<300).map { index in
            "{\"id\":\"q\(index)\",\"question\":\"prompt\",\"options\":[\"a\",\"b\"]}"
        }.joined(separator: ",")
        let json = "{\"questions\":[\(questions)]}"
        let parsed = WorkstreamQuestionPrompt.parse(toolInputJSON: json)
        #expect(parsed.count == 256)
        #expect(parsed.last?.id == "q255")

        let control = WorkstreamQuestionPrompt.parse(
            toolInputJSON: "{\"prompt\":\"bad\\u0000text\",\"options\":[\"ok\"]}"
        )
        #expect(control.first?.prompt == "")
        #expect(control.first?.options.count == 1)
    }

    @Test("oversized question input is ignored before JSON parsing")
    func oversizedInputIsIgnored() {
        let json = String(repeating: "x", count: 4 * 1024 * 1024 + 1)
        #expect(WorkstreamQuestionPrompt.parse(toolInputJSON: json).isEmpty)
    }

    @Test("deep question input is ignored before Foundation parsing")
    func deeplyNestedInputIsIgnored() {
        let json = String(repeating: "[", count: 65)
            + #"{"prompt":"x"}"#
            + String(repeating: "]", count: 65)
        #expect(WorkstreamQuestionPrompt.parse(toolInputJSON: json).isEmpty)
    }

    @Test("decoding persisted question payload rejects oversized arrays")
    func persistedQuestionPayloadRejectsOversizedArrays() throws {
        let rows = (0..<257).map {
            "{\"id\":\"q\($0)\",\"prompt\":\"p\",\"options\":[]}"
        }.joined(separator: ",")
        let json = "{\"question\":{\"requestId\":\"r\",\"questions\":[\(rows)]}}"
        let data = try #require(json.data(using: .utf8))
        do {
            _ = try JSONDecoder().decode(WorkstreamPayload.self, from: data)
            Issue.record("Oversized question payload was decoded")
        } catch {
            // Expected fail-closed behavior.
        }
    }
}
