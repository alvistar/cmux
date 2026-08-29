import Foundation

/// Bounds for context values before they are retained by a workstream item.
/// Hook payloads are untrusted and this type is public, so the limits belong
/// at the Codable boundary rather than only in the event wrapper.
enum WorkstreamContextSecurityLimits {
    static let maxPromptCount = 256
    static let maxToolBytes = 256
    static let maxStringBytes = 64 * 1024
    static let maxPathBytes = 4 * 1024
    static let maxRawPlanBytes = 4 * 1024 * 1024
    static let maxQuestionCount = 256
    static let maxOptionCount = 256
    static let maxIdentifierBytes = 256
    static let maxOptionLabelBytes = 16 * 1024

    static func boundedTrimmed(_ value: String, maxBytes: Int) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard maxBytes > 0, trimmed.utf8.count > maxBytes else { return trimmed }
        var result = ""
        result.reserveCapacity(maxBytes)
        var used = 0
        for scalar in trimmed.unicodeScalars {
            let width = String(scalar).utf8.count
            guard used + width <= maxBytes else { break }
            result.unicodeScalars.append(scalar)
            used += width
        }
        return result
    }
}

/// Extra nearby conversation state attached to a feed event.
///
/// Hooks are often invoked for a tool call, so the tool payload alone is
/// missing the user's ask and the agent's short explanation before the tool.
/// This context travels with the item and is persisted with the feed row.
public struct WorkstreamContext: Codable, Sendable, Equatable {
    public let lastUserMessage: String?
    public let assistantPreamble: String?
    public let planSummary: String?
    public let allowedPrompts: [WorkstreamAllowedPrompt]
    public let toolSummary: String?
    /// Agent permission mode near this event. Claude records `plan`
    /// for plan-mode sessions, which lets the Feed distinguish planning
    /// interview questions from normal AskUserQuestion calls.
    public let permissionMode: String?

    public init(
        lastUserMessage: String? = nil,
        assistantPreamble: String? = nil,
        planSummary: String? = nil,
        allowedPrompts: [WorkstreamAllowedPrompt] = [],
        toolSummary: String? = nil,
        permissionMode: String? = nil
    ) {
        self.lastUserMessage = Self.cleaned(lastUserMessage)
        self.assistantPreamble = Self.cleaned(assistantPreamble)
        self.planSummary = Self.cleaned(planSummary)
        self.allowedPrompts = Array(
            allowedPrompts.lazy
                .filter { !$0.prompt.isEmpty }
            .prefix(WorkstreamContextSecurityLimits.maxPromptCount)
        )
        self.toolSummary = Self.cleaned(toolSummary)
        self.permissionMode = Self.cleaned(permissionMode)
    }

    private enum CodingKeys: String, CodingKey {
        case lastUserMessage
        case assistantPreamble
        case planSummary
        case allowedPrompts
        case toolSummary
        case permissionMode
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            lastUserMessage: try Self.decodeString(
                c, key: .lastUserMessage, decoder: decoder
            ),
            assistantPreamble: try Self.decodeString(
                c, key: .assistantPreamble, decoder: decoder
            ),
            planSummary: try Self.decodeString(
                c, key: .planSummary, decoder: decoder
            ),
            allowedPrompts: try Self.decodePrompts(c, decoder: decoder),
            toolSummary: try Self.decodeString(
                c, key: .toolSummary, decoder: decoder
            ),
            permissionMode: try Self.decodeString(
                c, key: .permissionMode, decoder: decoder
            )
        )
    }

    private static func decodeString(
        _ container: KeyedDecodingContainer<CodingKeys>,
        key: CodingKeys,
        decoder: Decoder
    ) throws -> String? {
        guard let value = try container.decodeIfPresent(String.self, forKey: key) else {
            return nil
        }
        // Newlines are valid in messages and plans. NUL is not displayable and
        // can terminate C strings in downstream integrations, so reject it.
        guard value.utf8.count <= WorkstreamContextSecurityLimits.maxStringBytes,
              !value.unicodeScalars.contains(where: { $0.value == 0 }) else {
            throw invalid(decoder, "context string is too large or contains NUL")
        }
        return value
    }

    private static func decodePrompts(
        _ container: KeyedDecodingContainer<CodingKeys>,
        decoder: Decoder
    ) throws -> [WorkstreamAllowedPrompt] {
        guard container.contains(.allowedPrompts) else { return [] }
        if try container.decodeNil(forKey: .allowedPrompts) { return [] }

        var prompts = try container.nestedUnkeyedContainer(forKey: .allowedPrompts)
        guard (prompts.count ?? (WorkstreamContextSecurityLimits.maxPromptCount + 1))
                <= WorkstreamContextSecurityLimits.maxPromptCount else {
            throw invalid(decoder, "too many allowed prompts")
        }
        var result: [WorkstreamAllowedPrompt] = []
        result.reserveCapacity(min(
            prompts.count ?? 0,
            WorkstreamContextSecurityLimits.maxPromptCount
        ))
        while !prompts.isAtEnd {
            guard result.count < WorkstreamContextSecurityLimits.maxPromptCount else {
                throw invalid(decoder, "too many allowed prompts")
            }
            result.append(try prompts.decode(WorkstreamAllowedPrompt.self))
        }
        return result
    }

    private static func invalid(_ decoder: Decoder, _ description: String) -> DecodingError {
        DecodingError.dataCorrupted(
            DecodingError.Context(codingPath: decoder.codingPath, debugDescription: description)
        )
    }

    public var isEmpty: Bool {
        lastUserMessage == nil
            && assistantPreamble == nil
            && planSummary == nil
            && allowedPrompts.isEmpty
            && toolSummary == nil
            && permissionMode == nil
    }

    /// Returns a context where non-empty values from `self` win and
    /// missing fields fall back to the previous context in the workstream.
    public func mergingMissing(from fallback: WorkstreamContext?) -> WorkstreamContext {
        guard let fallback else { return self }
        return WorkstreamContext(
            lastUserMessage: lastUserMessage ?? fallback.lastUserMessage,
            assistantPreamble: assistantPreamble ?? fallback.assistantPreamble,
            planSummary: planSummary ?? fallback.planSummary,
            allowedPrompts: allowedPrompts.isEmpty ? fallback.allowedPrompts : allowedPrompts,
            toolSummary: toolSummary ?? fallback.toolSummary,
            permissionMode: permissionMode ?? fallback.permissionMode
        )
    }

    private static func cleaned(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = WorkstreamContextSecurityLimits.boundedTrimmed(
            value,
            maxBytes: WorkstreamContextSecurityLimits.maxStringBytes
        )
        return trimmed.isEmpty ? nil : trimmed
    }
}

public struct WorkstreamAllowedPrompt: Codable, Sendable, Equatable {
    public let tool: String
    public let prompt: String

    public init(tool: String, prompt: String) {
        self.tool = WorkstreamContextSecurityLimits.boundedTrimmed(
            tool,
            maxBytes: WorkstreamContextSecurityLimits.maxToolBytes
        )
        self.prompt = WorkstreamContextSecurityLimits.boundedTrimmed(
            prompt,
            maxBytes: WorkstreamContextSecurityLimits.maxStringBytes
        )
    }

    private enum CodingKeys: String, CodingKey {
        case tool
        case prompt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let tool = try c.decode(String.self, forKey: .tool)
        let prompt = try c.decode(String.self, forKey: .prompt)
        guard tool.utf8.count <= WorkstreamContextSecurityLimits.maxToolBytes,
              prompt.utf8.count <= WorkstreamContextSecurityLimits.maxStringBytes,
              !tool.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              !prompt.unicodeScalars.contains(where: { $0.value == 0 }) else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "allowed prompt is too large or contains invalid characters"
                )
            )
        }
        self.init(tool: tool, prompt: prompt)
    }
}

/// Parsed view of Claude's ExitPlanMode tool input.
///
/// Recent Claude versions pass a JSON object with `plan`,
/// `allowedPrompts`, and `planFilePath`. Older or unknown agents may pass
/// plain markdown. This parser keeps both forms displayable.
public struct WorkstreamExitPlanPreview: Sendable, Equatable {
    public let planText: String
    public let allowedPrompts: [WorkstreamAllowedPrompt]
    public let planFilePath: String?
    public let summary: String?

    public init(rawPlan: String) {
        let parsed = Self.parse(rawPlan)
        self.planText = WorkstreamContextSecurityLimits.boundedTrimmed(
            parsed.planText,
            maxBytes: WorkstreamContextSecurityLimits.maxStringBytes
        )
        self.allowedPrompts = parsed.allowedPrompts
        self.planFilePath = parsed.planFilePath.map {
            WorkstreamContextSecurityLimits.boundedTrimmed(
                $0,
                maxBytes: WorkstreamContextSecurityLimits.maxPathBytes
            )
        }
        self.summary = Self.summary(from: self.planText)
    }

    private static func parse(_ rawPlan: String) -> (
        planText: String,
        allowedPrompts: [WorkstreamAllowedPrompt],
        planFilePath: String?
    ) {
        guard rawPlan.utf8.count <= WorkstreamContextSecurityLimits.maxRawPlanBytes else {
            return (
                WorkstreamContextSecurityLimits.boundedTrimmed(
                    rawPlan,
                    maxBytes: WorkstreamContextSecurityLimits.maxStringBytes
                ),
                [],
                nil
            )
        }
        guard let data = rawPlan.data(using: .utf8),
              WorkstreamJSONGuard.isBounded(
                data,
                maximumBytes: WorkstreamContextSecurityLimits.maxRawPlanBytes
              ),
              let dict = try? JSONSerialization.jsonObject(
                with: data,
                options: [.fragmentsAllowed]
              ) as? [String: Any]
        else {
            return (rawPlan, [], nil)
        }

        let planText = cleaned(dict["plan"] as? String) ?? rawPlan
        let planFilePath = cleaned(
            (dict["planFilePath"] as? String)
                ?? (dict["plan_file_path"] as? String)
        )
        return (
            planText,
            parseAllowedPrompts(dict["allowedPrompts"]),
            planFilePath
        )
    }

    private static func parseAllowedPrompts(_ raw: Any?) -> [WorkstreamAllowedPrompt] {
        guard let raw else { return [] }
        if let rows = raw as? [[String: Any]] {
            return rows.prefix(WorkstreamContextSecurityLimits.maxPromptCount).compactMap { row in
                let prompt = cleaned(row["prompt"] as? String)
                    ?? cleaned(row["description"] as? String)
                    ?? cleaned(row["text"] as? String)
                guard let prompt else { return nil }
                let tool = cleaned(row["tool"] as? String)
                    ?? cleaned(row["toolName"] as? String)
                    ?? ""
                return WorkstreamAllowedPrompt(tool: tool, prompt: prompt)
            }
        }
        if let rows = raw as? [Any] {
            return rows.prefix(WorkstreamContextSecurityLimits.maxPromptCount).compactMap { row in
                if let text = cleaned(row as? String) {
                    return WorkstreamAllowedPrompt(tool: "", prompt: text)
                }
                guard let dict = row as? [String: Any] else { return nil }
                let prompt = cleaned(dict["prompt"] as? String)
                    ?? cleaned(dict["description"] as? String)
                    ?? cleaned(dict["text"] as? String)
                guard let prompt else { return nil }
                let tool = cleaned(dict["tool"] as? String)
                    ?? cleaned(dict["toolName"] as? String)
                    ?? ""
                return WorkstreamAllowedPrompt(tool: tool, prompt: prompt)
            }
        }
        return []
    }

    private static func summary(from planText: String) -> String? {
        var firstHeading: String?
        for rawLine in planText.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            if line.hasPrefix("#") {
                let heading = line.trimmingCharacters(in: CharacterSet(charactersIn: "# "))
                if firstHeading == nil, !heading.isEmpty {
                    firstHeading = heading
                }
                continue
            }
            if line.hasPrefix("- ") || line.hasPrefix("* ") {
                return String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            }
            if let numbered = line.range(
                of: #"^\d+\.\s+(.+)$"#,
                options: .regularExpression
            ) {
                let text = String(line[numbered])
                if let dot = text.firstIndex(of: ".") {
                    return String(text[text.index(after: dot)...])
                        .trimmingCharacters(in: .whitespaces)
                }
            }
            return line
        }
        return firstHeading
    }

    private static func cleaned(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = WorkstreamContextSecurityLimits.boundedTrimmed(
            value,
            maxBytes: WorkstreamContextSecurityLimits.maxStringBytes
        )
        return trimmed.isEmpty ? nil : trimmed
    }
}
