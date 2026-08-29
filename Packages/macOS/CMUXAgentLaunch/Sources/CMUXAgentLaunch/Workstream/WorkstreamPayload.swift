import Foundation

private enum WorkstreamPayloadSecurityLimits {
    static let maxIdentifierBytes = 256
    static let maxTextBytes = 64 * 1024
    static let maxOptionTextBytes = 16 * 1024
    static let maxQuestionCount = 256
    static let maxOptionCount = 256
    static let maxTodoCount = 256
    static let maxToolInputBytes = 4 * 1024 * 1024

    static func bounded(_ value: String?, maxBytes: Int) -> String? {
        guard let value,
              !value.unicodeScalars.contains(where: { scalar in
                  CharacterSet.controlCharacters.contains(scalar)
                      && scalar.value != 0x09
                      && scalar.value != 0x0A
                      && scalar.value != 0x0D
              }) else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard trimmed.utf8.count > maxBytes else { return trimmed }
        var result = ""
        result.reserveCapacity(maxBytes)
        var used = 0
        for scalar in trimmed.unicodeScalars {
            let width = String(scalar).utf8.count
            guard used + width <= maxBytes else { break }
            result.unicodeScalars.append(scalar)
            used += width
        }
        return result.isEmpty ? nil : result
    }

    static func validate(
        _ value: String?,
        maxBytes: Int,
        decoder: Decoder,
        field: String,
        required: Bool = false
    ) throws -> String? {
        guard let value else {
            if required {
                throw invalid(decoder, "missing \(field)")
            }
            return nil
        }
        guard value.utf8.count <= maxBytes,
              !value.unicodeScalars.contains(where: { scalar in
                  CharacterSet.controlCharacters.contains(scalar)
                      && scalar.value != 0x09
                      && scalar.value != 0x0A
                      && scalar.value != 0x0D
              }) else {
            throw invalid(decoder, "invalid \(field)")
        }
        if required, value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw invalid(decoder, "empty \(field)")
        }
        return value
    }

    static func invalid(_ decoder: Decoder, _ description: String) -> DecodingError {
        DecodingError.dataCorrupted(
            DecodingError.Context(codingPath: decoder.codingPath, debugDescription: description)
        )
    }
}

/// Inline permission decision modes the user can pick on a
/// `.permissionRequest` item. Wire format uses the lowercase raw values.
public enum WorkstreamPermissionMode: String, Codable, Sendable, Equatable, CaseIterable {
    case once
    case always
    case all
    case bypass
    case deny
}

/// Inline plan-mode decision the user can pick on an `.exitPlan` item.
public enum WorkstreamExitPlanMode: String, Codable, Sendable, Equatable, CaseIterable {
    case ultraplan
    case bypassPermissions
    case autoAccept
    case manual
    case deny
}

/// Single option on an `.question` item.
public struct WorkstreamQuestionOption: Codable, Sendable, Equatable {
    public let id: String
    public let label: String
    /// Optional longer description for each option. When present,
    /// the Feed renders the option in long-form card style with the
    /// description as secondary text.
    public let description: String?

    public init(id: String, label: String, description: String? = nil) {
        self.id = WorkstreamPayloadSecurityLimits.bounded(
            id,
            maxBytes: WorkstreamPayloadSecurityLimits.maxIdentifierBytes
        ) ?? "option"
        self.label = WorkstreamPayloadSecurityLimits.bounded(
            label,
            maxBytes: WorkstreamPayloadSecurityLimits.maxOptionTextBytes
        ) ?? self.id
        self.description = WorkstreamPayloadSecurityLimits.bounded(
            description,
            maxBytes: WorkstreamPayloadSecurityLimits.maxOptionTextBytes
        )
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case label
        case description
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let id = try WorkstreamPayloadSecurityLimits.validate(
            try c.decodeIfPresent(String.self, forKey: .id),
            maxBytes: WorkstreamPayloadSecurityLimits.maxIdentifierBytes,
            decoder: decoder,
            field: "option id",
            required: true
        )!
        let label = try WorkstreamPayloadSecurityLimits.validate(
            try c.decodeIfPresent(String.self, forKey: .label),
            maxBytes: WorkstreamPayloadSecurityLimits.maxOptionTextBytes,
            decoder: decoder,
            field: "option label",
            required: true
        )!
        let description = try WorkstreamPayloadSecurityLimits.validate(
            try c.decodeIfPresent(String.self, forKey: .description),
            maxBytes: WorkstreamPayloadSecurityLimits.maxOptionTextBytes,
            decoder: decoder,
            field: "option description"
        )
        self.init(id: id, label: label, description: description)
    }
}

/// One prompt inside a `.question` payload. Claude Code's
/// `AskUserQuestion` tool can include several questions in a single
/// call, so a payload carries an array of these.
public struct WorkstreamQuestionPrompt: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    /// Optional short header / category (e.g. Claude's "[Demo task]").
    /// Rendered above the prompt when present.
    public let header: String?
    public let prompt: String
    public let multiSelect: Bool
    public let options: [WorkstreamQuestionOption]

    public init(
        id: String,
        header: String? = nil,
        prompt: String,
        multiSelect: Bool,
        options: [WorkstreamQuestionOption]
    ) {
        self.id = WorkstreamPayloadSecurityLimits.bounded(
            id,
            maxBytes: WorkstreamPayloadSecurityLimits.maxIdentifierBytes
        ) ?? "question"
        self.header = WorkstreamPayloadSecurityLimits.bounded(
            header,
            maxBytes: WorkstreamPayloadSecurityLimits.maxOptionTextBytes
        )
        self.prompt = WorkstreamPayloadSecurityLimits.bounded(
            prompt,
            maxBytes: WorkstreamPayloadSecurityLimits.maxTextBytes
        ) ?? ""
        self.multiSelect = multiSelect
        self.options = Array(options.prefix(WorkstreamPayloadSecurityLimits.maxOptionCount))
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case header
        case prompt
        case multiSelect
        case options
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let id = try WorkstreamPayloadSecurityLimits.validate(
            try c.decodeIfPresent(String.self, forKey: .id),
            maxBytes: WorkstreamPayloadSecurityLimits.maxIdentifierBytes,
            decoder: decoder,
            field: "question id",
            required: true
        )!
        let header = try WorkstreamPayloadSecurityLimits.validate(
            try c.decodeIfPresent(String.self, forKey: .header),
            maxBytes: WorkstreamPayloadSecurityLimits.maxOptionTextBytes,
            decoder: decoder,
            field: "question header"
        )
        let prompt = try WorkstreamPayloadSecurityLimits.validate(
            try c.decodeIfPresent(String.self, forKey: .prompt),
            maxBytes: WorkstreamPayloadSecurityLimits.maxTextBytes,
            decoder: decoder,
            field: "question prompt",
            required: true
        )!
        let multiSelect = try c.decodeIfPresent(Bool.self, forKey: .multiSelect) ?? false
        var options: [WorkstreamQuestionOption] = []
        if c.contains(.options), !((try? c.decodeNil(forKey: .options)) ?? false) {
            var container = try c.nestedUnkeyedContainer(forKey: .options)
            guard (container.count ?? (WorkstreamPayloadSecurityLimits.maxOptionCount + 1))
                    <= WorkstreamPayloadSecurityLimits.maxOptionCount else {
                throw WorkstreamPayloadSecurityLimits.invalid(decoder, "too many question options")
            }
            while !container.isAtEnd {
                options.append(try container.decode(WorkstreamQuestionOption.self))
            }
        }
        self.init(
            id: id,
            header: header,
            prompt: prompt,
            multiSelect: multiSelect,
            options: options
        )
    }
}

/// Task-list entry reported by Claude's `TodoWrite` tool or equivalent.
public struct WorkstreamTaskTodo: Codable, Sendable, Equatable {
    public enum State: String, Codable, Sendable, Equatable {
        case pending
        case inProgress
        case completed
    }

    public let id: String
    public let content: String
    public let state: State

    public init(id: String, content: String, state: State) {
        self.id = WorkstreamPayloadSecurityLimits.bounded(
            id,
            maxBytes: WorkstreamPayloadSecurityLimits.maxIdentifierBytes
        ) ?? "todo"
        self.content = WorkstreamPayloadSecurityLimits.bounded(
            content,
            maxBytes: WorkstreamPayloadSecurityLimits.maxTextBytes
        ) ?? ""
        self.state = state
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case content
        case state
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let id = try WorkstreamPayloadSecurityLimits.validate(
            try c.decodeIfPresent(String.self, forKey: .id),
            maxBytes: WorkstreamPayloadSecurityLimits.maxIdentifierBytes,
            decoder: decoder,
            field: "todo id",
            required: true
        )!
        let content = try WorkstreamPayloadSecurityLimits.validate(
            try c.decodeIfPresent(String.self, forKey: .content),
            maxBytes: WorkstreamPayloadSecurityLimits.maxTextBytes,
            decoder: decoder,
            field: "todo content",
            required: true
        )!
        let state = try c.decode(State.self, forKey: .state)
        self.init(id: id, content: content, state: state)
    }
}

/// Kind-specific payload for a `WorkstreamItem`.
public enum WorkstreamPayload: Codable, Sendable, Equatable {
    case permissionRequest(
        requestId: String,
        toolName: String,
        toolInputJSON: String,
        pattern: String?
    )
    case exitPlan(
        requestId: String,
        plan: String,
        defaultMode: WorkstreamExitPlanMode
    )
    case question(
        requestId: String,
        questions: [WorkstreamQuestionPrompt]
    )
    case toolUse(toolName: String, toolInputJSON: String)
    case toolResult(toolName: String, resultJSON: String, isError: Bool)
    case userPrompt(text: String)
    case assistantMessage(text: String)
    case sessionStart
    case sessionEnd
    case stop(reason: String?)
    case todos([WorkstreamTaskTodo])

    private enum CaseKey: String, CodingKey {
        case permissionRequest
        case exitPlan
        case question
        case toolUse
        case toolResult
        case userPrompt
        case assistantMessage
        case sessionStart
        case sessionEnd
        case stop
        case todos
    }

    private enum PermissionKeys: String, CodingKey {
        case requestId
        case toolName
        case toolInputJSON
        case pattern
    }

    private enum ExitPlanKeys: String, CodingKey {
        case requestId
        case plan
        case defaultMode
    }

    private enum QuestionKeys: String, CodingKey {
        case requestId
        case questions
        case prompt
        case options
        case multiSelect
    }

    private enum ToolUseKeys: String, CodingKey {
        case toolName
        case toolInputJSON
    }

    private enum ToolResultKeys: String, CodingKey {
        case toolName
        case resultJSON
        case isError
    }

    private enum TextKeys: String, CodingKey {
        case text
    }

    private enum StopKeys: String, CodingKey {
        case reason
    }

    private enum UnlabeledKeys: String, CodingKey {
        case value = "_0"
    }

    private static func requiredString<K: CodingKey>(
        _ container: KeyedDecodingContainer<K>,
        key: K,
        decoder: Decoder,
        maxBytes: Int,
        field: String
    ) throws -> String {
        try WorkstreamPayloadSecurityLimits.validate(
            try container.decodeIfPresent(String.self, forKey: key),
            maxBytes: maxBytes,
            decoder: decoder,
            field: field,
            required: true
        )!
    }

    private static func optionalString<K: CodingKey>(
        _ container: KeyedDecodingContainer<K>,
        key: K,
        decoder: Decoder,
        maxBytes: Int,
        field: String
    ) throws -> String? {
        try WorkstreamPayloadSecurityLimits.validate(
            try container.decodeIfPresent(String.self, forKey: key),
            maxBytes: maxBytes,
            decoder: decoder,
            field: field
        )
    }

    private static func decodeQuestions(
        _ container: KeyedDecodingContainer<QuestionKeys>,
        decoder: Decoder
    ) throws -> [WorkstreamQuestionPrompt]? {
        guard container.contains(.questions) else { return nil }
        if try container.decodeNil(forKey: .questions) { return nil }
        var nested = try container.nestedUnkeyedContainer(forKey: .questions)
        guard (nested.count ?? (WorkstreamPayloadSecurityLimits.maxQuestionCount + 1))
                <= WorkstreamPayloadSecurityLimits.maxQuestionCount else {
            throw WorkstreamPayloadSecurityLimits.invalid(decoder, "too many questions")
        }
        var result: [WorkstreamQuestionPrompt] = []
        result.reserveCapacity(nested.count ?? 0)
        while !nested.isAtEnd {
            result.append(try nested.decode(WorkstreamQuestionPrompt.self))
        }
        return result
    }

    private static func decodeOptions(
        _ container: KeyedDecodingContainer<QuestionKeys>,
        decoder: Decoder
    ) throws -> [WorkstreamQuestionOption] {
        guard container.contains(.options) else {
            return []
        }
        if try container.decodeNil(forKey: .options) { return [] }
        var nested = try container.nestedUnkeyedContainer(forKey: .options)
        guard (nested.count ?? (WorkstreamPayloadSecurityLimits.maxOptionCount + 1))
                <= WorkstreamPayloadSecurityLimits.maxOptionCount else {
            throw WorkstreamPayloadSecurityLimits.invalid(decoder, "too many question options")
        }
        var result: [WorkstreamQuestionOption] = []
        result.reserveCapacity(nested.count ?? 0)
        while !nested.isAtEnd {
            result.append(try nested.decode(WorkstreamQuestionOption.self))
        }
        return result
    }

    private static func decodeTodos(
        _ container: KeyedDecodingContainer<UnlabeledKeys>,
        decoder: Decoder
    ) throws -> [WorkstreamTaskTodo] {
        var nested = try container.nestedUnkeyedContainer(forKey: .value)
        guard (nested.count ?? (WorkstreamPayloadSecurityLimits.maxTodoCount + 1))
                <= WorkstreamPayloadSecurityLimits.maxTodoCount else {
            throw WorkstreamPayloadSecurityLimits.invalid(decoder, "too many todos")
        }
        var result: [WorkstreamTaskTodo] = []
        result.reserveCapacity(nested.count ?? 0)
        while !nested.isAtEnd {
            result.append(try nested.decode(WorkstreamTaskTodo.self))
        }
        return result
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CaseKey.self)
        guard let key = c.allKeys.first else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Expected WorkstreamPayload case"
                )
            )
        }

        switch key {
        case .permissionRequest:
            let p = try c.nestedContainer(keyedBy: PermissionKeys.self, forKey: key)
            self = .permissionRequest(
                requestId: try Self.requiredString(
                    p, key: .requestId, decoder: decoder,
                    maxBytes: WorkstreamPayloadSecurityLimits.maxIdentifierBytes,
                    field: "permission request id"
                ),
                toolName: try Self.requiredString(
                    p, key: .toolName, decoder: decoder,
                    maxBytes: WorkstreamPayloadSecurityLimits.maxIdentifierBytes,
                    field: "permission tool name"
                ),
                toolInputJSON: try Self.requiredString(
                    p, key: .toolInputJSON, decoder: decoder,
                    maxBytes: WorkstreamPayloadSecurityLimits.maxToolInputBytes,
                    field: "permission tool input"
                ),
                pattern: try Self.optionalString(
                    p, key: .pattern, decoder: decoder,
                    maxBytes: WorkstreamPayloadSecurityLimits.maxTextBytes,
                    field: "permission pattern"
                )
            )
        case .exitPlan:
            let p = try c.nestedContainer(keyedBy: ExitPlanKeys.self, forKey: key)
            self = .exitPlan(
                requestId: try Self.requiredString(
                    p, key: .requestId, decoder: decoder,
                    maxBytes: WorkstreamPayloadSecurityLimits.maxIdentifierBytes,
                    field: "exit-plan request id"
                ),
                plan: try Self.requiredString(
                    p, key: .plan, decoder: decoder,
                    maxBytes: WorkstreamContextSecurityLimits.maxRawPlanBytes,
                    field: "exit-plan text"
                ),
                defaultMode: try p.decode(WorkstreamExitPlanMode.self, forKey: .defaultMode)
            )
        case .question:
            let p = try c.nestedContainer(keyedBy: QuestionKeys.self, forKey: key)
            let requestId = try Self.requiredString(
                p, key: .requestId, decoder: decoder,
                maxBytes: WorkstreamPayloadSecurityLimits.maxIdentifierBytes,
                field: "question request id"
            )
            if let questions = try Self.decodeQuestions(p, decoder: decoder) {
                self = .question(requestId: requestId, questions: questions)
            } else {
                self = .question(
                    requestId: requestId,
                    questions: [
                        WorkstreamQuestionPrompt(
                            id: "q0",
                            prompt: try Self.optionalString(
                                p, key: .prompt, decoder: decoder,
                                maxBytes: WorkstreamPayloadSecurityLimits.maxTextBytes,
                                field: "question prompt"
                            ) ?? "",
                            multiSelect: try p.decodeIfPresent(Bool.self, forKey: .multiSelect) ?? false,
                            options: try Self.decodeOptions(p, decoder: decoder)
                        )
                    ]
                )
            }
        case .toolUse:
            let p = try c.nestedContainer(keyedBy: ToolUseKeys.self, forKey: key)
            self = .toolUse(
                toolName: try Self.requiredString(
                    p, key: .toolName, decoder: decoder,
                    maxBytes: WorkstreamPayloadSecurityLimits.maxIdentifierBytes,
                    field: "tool name"
                ),
                toolInputJSON: try Self.requiredString(
                    p, key: .toolInputJSON, decoder: decoder,
                    maxBytes: WorkstreamPayloadSecurityLimits.maxToolInputBytes,
                    field: "tool input"
                )
            )
        case .toolResult:
            let p = try c.nestedContainer(keyedBy: ToolResultKeys.self, forKey: key)
            self = .toolResult(
                toolName: try Self.requiredString(
                    p, key: .toolName, decoder: decoder,
                    maxBytes: WorkstreamPayloadSecurityLimits.maxIdentifierBytes,
                    field: "result tool name"
                ),
                resultJSON: try Self.requiredString(
                    p, key: .resultJSON, decoder: decoder,
                    maxBytes: WorkstreamPayloadSecurityLimits.maxToolInputBytes,
                    field: "tool result"
                ),
                isError: try p.decode(Bool.self, forKey: .isError)
            )
        case .userPrompt:
            let p = try c.nestedContainer(keyedBy: TextKeys.self, forKey: key)
            self = .userPrompt(text: try Self.requiredString(
                p, key: .text, decoder: decoder,
                maxBytes: WorkstreamPayloadSecurityLimits.maxTextBytes,
                field: "user prompt"
            ))
        case .assistantMessage:
            let p = try c.nestedContainer(keyedBy: TextKeys.self, forKey: key)
            self = .assistantMessage(text: try Self.requiredString(
                p, key: .text, decoder: decoder,
                maxBytes: WorkstreamPayloadSecurityLimits.maxTextBytes,
                field: "assistant message"
            ))
        case .sessionStart:
            self = .sessionStart
        case .sessionEnd:
            self = .sessionEnd
        case .stop:
            let p = try c.nestedContainer(keyedBy: StopKeys.self, forKey: key)
            self = .stop(reason: try Self.optionalString(
                p, key: .reason, decoder: decoder,
                maxBytes: WorkstreamPayloadSecurityLimits.maxTextBytes,
                field: "stop reason"
            ))
        case .todos:
            let p = try c.nestedContainer(keyedBy: UnlabeledKeys.self, forKey: key)
            self = .todos(try Self.decodeTodos(p, decoder: decoder))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CaseKey.self)
        switch self {
        case .permissionRequest(let requestId, let toolName, let toolInputJSON, let pattern):
            var p = c.nestedContainer(keyedBy: PermissionKeys.self, forKey: .permissionRequest)
            try p.encode(requestId, forKey: .requestId)
            try p.encode(toolName, forKey: .toolName)
            try p.encode(toolInputJSON, forKey: .toolInputJSON)
            try p.encodeIfPresent(pattern, forKey: .pattern)
        case .exitPlan(let requestId, let plan, let defaultMode):
            var p = c.nestedContainer(keyedBy: ExitPlanKeys.self, forKey: .exitPlan)
            try p.encode(requestId, forKey: .requestId)
            try p.encode(plan, forKey: .plan)
            try p.encode(defaultMode, forKey: .defaultMode)
        case .question(let requestId, let questions):
            var p = c.nestedContainer(keyedBy: QuestionKeys.self, forKey: .question)
            try p.encode(requestId, forKey: .requestId)
            try p.encode(questions, forKey: .questions)
        case .toolUse(let toolName, let toolInputJSON):
            var p = c.nestedContainer(keyedBy: ToolUseKeys.self, forKey: .toolUse)
            try p.encode(toolName, forKey: .toolName)
            try p.encode(toolInputJSON, forKey: .toolInputJSON)
        case .toolResult(let toolName, let resultJSON, let isError):
            var p = c.nestedContainer(keyedBy: ToolResultKeys.self, forKey: .toolResult)
            try p.encode(toolName, forKey: .toolName)
            try p.encode(resultJSON, forKey: .resultJSON)
            try p.encode(isError, forKey: .isError)
        case .userPrompt(let text):
            var p = c.nestedContainer(keyedBy: TextKeys.self, forKey: .userPrompt)
            try p.encode(text, forKey: .text)
        case .assistantMessage(let text):
            var p = c.nestedContainer(keyedBy: TextKeys.self, forKey: .assistantMessage)
            try p.encode(text, forKey: .text)
        case .sessionStart:
            _ = c.nestedContainer(keyedBy: UnlabeledKeys.self, forKey: .sessionStart)
        case .sessionEnd:
            _ = c.nestedContainer(keyedBy: UnlabeledKeys.self, forKey: .sessionEnd)
        case .stop(let reason):
            var p = c.nestedContainer(keyedBy: StopKeys.self, forKey: .stop)
            try p.encodeIfPresent(reason, forKey: .reason)
        case .todos(let todos):
            var p = c.nestedContainer(keyedBy: UnlabeledKeys.self, forKey: .todos)
            try p.encode(todos, forKey: .value)
        }
    }
}
