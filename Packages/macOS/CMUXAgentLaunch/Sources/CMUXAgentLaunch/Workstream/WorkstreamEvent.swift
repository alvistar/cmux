import Foundation

/// Bounds for hook events before they enter Feed or the agent-session
/// registry. Socket framing has a byte limit, but this type is also public and
/// is decoded by alternate transports and tests.
private enum WorkstreamEventSecurityLimits {
    static let maxSessionIDBytes = 512
    static let maxSourceBytes = 64
    static let maxBindingBytes = 512
    static let maxPathBytes = 4 * 1024
    static let maxToolNameBytes = 256
    static let maxRequestIDBytes = 512
    static let maxToolInputBytes = 4 * 1024 * 1024
    static let maxExtraFields = 1_024
    static let maxExtraJSONBytes = 4 * 1024 * 1024
    static let maxJSONDepth = 64
    static let maxJSONContainerItems = 200_000
    static let maxJSONStringBytes = 4 * 1024 * 1024
    static let maxContextPrompts = 256
    static let maxContextStringBytes = 64 * 1024
    static let maxDateSeconds = 100_000_000_000.0
}

/// Wire frame sent from hook subcommands and the OpenCode plugin to the
/// cmux socket, then materialized into a `WorkstreamItem` by the store.
///
/// Field names mirror Vibe Island's hook payload format exactly so existing
/// agent payloads pass through untouched: `session_id`, `hook_event_name`,
/// `workspace_id`, `cwd`, `tool_name`, `tool_input`, `_source`, `_ppid`,
/// `_opencode_request_id`. `context` is cmux-specific and optional.
public struct WorkstreamEvent: Codable, Sendable, Equatable {
    public let sessionId: String
    public let hookEventName: HookEventName
    public let source: String
    public let workspaceId: String?
    public let surfaceId: String?
    public let transcriptPath: String?
    public let cwd: String?
    public let toolName: String?
    public let toolInputJSON: String?
    /// Whether a completed tool reported failure.
    public let isError: Bool?
    public let context: WorkstreamContext?
    public let requestId: String?
    public let ppid: Int?
    public let receivedAt: Date
    public let extraFieldsJSON: String?

    public init(
        sessionId: String,
        hookEventName: HookEventName,
        source: String,
        workspaceId: String? = nil,
        surfaceId: String? = nil,
        transcriptPath: String? = nil,
        cwd: String? = nil,
        toolName: String? = nil,
        toolInputJSON: String? = nil,
        isError: Bool? = nil,
        context: WorkstreamContext? = nil,
        requestId: String? = nil,
        ppid: Int? = nil,
        receivedAt: Date = Date(),
        extraFieldsJSON: String? = nil
    ) {
        self.sessionId = Self.boundedDirect(
            sessionId,
            maxBytes: WorkstreamEventSecurityLimits.maxSessionIDBytes,
            allowControls: false
        ) ?? ""
        self.hookEventName = hookEventName
        self.source = Self.validSourceDirect(source)
        self.workspaceId = Self.boundedDirect(
            workspaceId,
            maxBytes: WorkstreamEventSecurityLimits.maxBindingBytes,
            allowControls: false
        )
        self.surfaceId = Self.boundedDirect(
            surfaceId,
            maxBytes: WorkstreamEventSecurityLimits.maxBindingBytes,
            allowControls: false
        )
        self.transcriptPath = Self.boundedDirect(
            transcriptPath,
            maxBytes: WorkstreamEventSecurityLimits.maxPathBytes,
            allowControls: false
        )
        self.cwd = Self.boundedDirect(
            cwd,
            maxBytes: WorkstreamEventSecurityLimits.maxPathBytes,
            allowControls: false
        )
        self.toolName = Self.boundedDirect(
            toolName,
            maxBytes: WorkstreamEventSecurityLimits.maxToolNameBytes,
            allowControls: false
        )
        self.toolInputJSON = Self.boundedDirect(
            toolInputJSON,
            maxBytes: WorkstreamEventSecurityLimits.maxToolInputBytes,
            allowControls: true
        )
        self.isError = isError
        self.context = context
        self.requestId = Self.boundedDirect(
            requestId,
            maxBytes: WorkstreamEventSecurityLimits.maxRequestIDBytes,
            allowControls: false
        )
        self.ppid = ppid.flatMap { $0 > 0 && $0 <= Int(Int32.max) ? $0 : nil }
        let seconds = receivedAt.timeIntervalSince1970
        self.receivedAt = seconds.isFinite && abs(seconds) <= WorkstreamEventSecurityLimits.maxDateSeconds
            ? receivedAt
            : Date()
        self.extraFieldsJSON = Self.boundedDirect(
            extraFieldsJSON,
            maxBytes: WorkstreamEventSecurityLimits.maxExtraJSONBytes,
            allowControls: true
        )
    }

    /// Hook event discriminator. Values match the strings Vibe Island and
    /// cmux hook wrappers already emit on stdin so no translation layer is
    /// needed.
    public enum HookEventName: String, Codable, Sendable, Equatable {
        case sessionStart = "SessionStart"
        case sessionEnd = "SessionEnd"
        case userPromptSubmit = "UserPromptSubmit"
        case preToolUse = "PreToolUse"
        case postToolUse = "PostToolUse"
        /// A tool execution failed, timed out, or was denied.
        case postToolUseFailure = "PostToolUseFailure"
        /// Codex compaction is about to start.
        case preCompact = "PreCompact"
        /// Codex compaction completed.
        case postCompact = "PostCompact"
        case permissionRequest = "PermissionRequest"
        case askUserQuestion = "AskUserQuestion"
        case exitPlanMode = "ExitPlanMode"
        case todoWrite = "TodoWrite"
        case stop = "Stop"
        /// Codex started a subagent run.
        case subagentStart = "SubagentStart"
        case subagentStop = "SubagentStop"
        case notification = "Notification"
    }

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case sessionId = "session_id"
        case hookEventName = "hook_event_name"
        case source = "_source"
        case workspaceId = "workspace_id"
        case surfaceId = "surface_id"
        case transcriptPath = "transcript_path"
        case cwd
        case toolName = "tool_name"
        case toolInputJSON = "tool_input"
        case isError = "is_error"
        case context
        case requestId = "_opencode_request_id"
        case ppid = "_ppid"
        case receivedAt = "_received_at"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let sessionId = try Self.requiredString(
            c,
            key: .sessionId,
            decoder: decoder,
            maxBytes: WorkstreamEventSecurityLimits.maxSessionIDBytes,
            field: "session_id"
        )
        self.hookEventName = try c.decode(HookEventName.self, forKey: .hookEventName)
        let source = try Self.requiredSource(c, decoder: decoder)
        let workspaceId = try Self.optionalString(
            c,
            key: .workspaceId,
            decoder: decoder,
            maxBytes: WorkstreamEventSecurityLimits.maxBindingBytes,
            field: "workspace_id"
        )
        let surfaceId = try Self.optionalString(
            c,
            key: .surfaceId,
            decoder: decoder,
            maxBytes: WorkstreamEventSecurityLimits.maxBindingBytes,
            field: "surface_id"
        )
        let transcriptPath = try Self.optionalString(
            c,
            key: .transcriptPath,
            decoder: decoder,
            maxBytes: WorkstreamEventSecurityLimits.maxPathBytes,
            field: "transcript_path"
        )
        let cwd = try Self.optionalString(
            c,
            key: .cwd,
            decoder: decoder,
            maxBytes: WorkstreamEventSecurityLimits.maxPathBytes,
            field: "cwd"
        )
        let toolName = try Self.optionalString(
            c,
            key: .toolName,
            decoder: decoder,
            maxBytes: WorkstreamEventSecurityLimits.maxToolNameBytes,
            field: "tool_name"
        )
        self.isError = try c.decodeIfPresent(Bool.self, forKey: .isError)
        let context = try c.decodeIfPresent(WorkstreamContext.self, forKey: .context)
        if let context, !Self.isBounded(context) {
            throw Self.invalid(decoder, "context exceeds event limits")
        }
        let requestId = try Self.optionalString(
            c,
            key: .requestId,
            decoder: decoder,
            maxBytes: WorkstreamEventSecurityLimits.maxRequestIDBytes,
            field: "_opencode_request_id"
        )
        if let ppid = try c.decodeIfPresent(Int.self, forKey: .ppid) {
            guard ppid > 0, ppid <= Int(Int32.max) else {
                throw Self.invalid(decoder, "_ppid is out of range")
            }
            self.ppid = ppid
        } else {
            self.ppid = nil
        }
        let receivedAt = try c.decodeIfPresent(Date.self, forKey: .receivedAt) ?? Date()
        let seconds = receivedAt.timeIntervalSince1970
        guard seconds.isFinite, abs(seconds) <= WorkstreamEventSecurityLimits.maxDateSeconds else {
            throw Self.invalid(decoder, "_received_at is out of range")
        }
        self.sessionId = sessionId
        self.source = source
        self.workspaceId = workspaceId
        self.surfaceId = surfaceId
        self.transcriptPath = transcriptPath
        self.cwd = cwd
        self.toolName = toolName
        self.context = context
        self.requestId = requestId
        self.receivedAt = receivedAt
        let knownKeys = Set(CodingKeys.allCases.map(\.stringValue))
        let dynamic = try decoder.container(keyedBy: JSONDynamicKey.self)
        guard dynamic.allKeys.count <= WorkstreamEventSecurityLimits.maxExtraFields else {
            throw Self.invalid(decoder, "too many extra event fields")
        }
        var extra: [String: AnyJSON] = [:]
        for key in dynamic.allKeys where !knownKeys.contains(key.stringValue) {
            guard Self.isSafeString(
                key.stringValue,
                maxBytes: WorkstreamEventSecurityLimits.maxBindingBytes,
                allowControls: false
            ) else {
                throw Self.invalid(decoder, "extra event field name is invalid")
            }
            extra[key.stringValue] = try dynamic.decode(AnyJSON.self, forKey: key)
        }
        if extra.isEmpty {
            self.extraFieldsJSON = nil
        } else {
            let encoded = AnyJSON.object(extra).asJSONString
            guard encoded.utf8.count <= WorkstreamEventSecurityLimits.maxExtraJSONBytes else {
                throw Self.invalid(decoder, "extra event fields are too large")
            }
            self.extraFieldsJSON = encoded
        }
        // tool_input can be any JSON shape (object, array, scalar, string).
        // We normalize to a string: incoming objects/arrays are re-serialized
        // via JSONSerialization; incoming strings are stored verbatim so
        // consumers can parse whatever agent-specific structure they want.
        if c.contains(.toolInputJSON) {
            let raw = try c.decode(AnyJSON.self, forKey: .toolInputJSON)
            // A scalar string is already the hook's opaque tool-input text,
            // not a JSON string that should gain another pair of quotes.
            // Object/array/scalar JSON values still use their canonical form.
            let encoded: String
            if case let .string(value) = raw {
                encoded = value
            } else {
                encoded = raw.asJSONString
            }
            guard encoded.utf8.count <= WorkstreamEventSecurityLimits.maxToolInputBytes else {
                throw Self.invalid(decoder, "tool_input is too large")
            }
            self.toolInputJSON = encoded
        } else {
            self.toolInputJSON = nil
        }
    }

    private static func requiredString(
        _ container: KeyedDecodingContainer<CodingKeys>,
        key: CodingKeys,
        decoder: Decoder,
        maxBytes: Int,
        field: String
    ) throws -> String {
        let value = try container.decode(String.self, forKey: key)
        guard !value.isEmpty,
              isSafeString(value, maxBytes: maxBytes, allowControls: false) else {
            throw invalid(decoder, "\(field) is invalid")
        }
        return value
    }

    private static func boundedDirect(
        _ value: String?,
        maxBytes: Int,
        allowControls: Bool
    ) -> String? {
        guard let value,
              value.utf8.count <= maxBytes,
              value.unicodeScalars.allSatisfy({ scalar in
                  scalar.value != 0
                      && (allowControls || !CharacterSet.controlCharacters.contains(scalar))
              }) else {
            return nil
        }
        return value
    }

    private static func validSourceDirect(_ value: String) -> String {
        guard value.utf8.count <= WorkstreamEventSecurityLimits.maxSourceBytes,
              !value.isEmpty,
              value.unicodeScalars.allSatisfy({ scalar in
                  (scalar.value >= 0x30 && scalar.value <= 0x39)
                      || (scalar.value >= 0x41 && scalar.value <= 0x5A)
                      || (scalar.value >= 0x61 && scalar.value <= 0x7A)
                      || scalar == "-" || scalar == "_" || scalar == "."
              }) else {
            return ""
        }
        return value
    }

    private static func optionalString(
        _ container: KeyedDecodingContainer<CodingKeys>,
        key: CodingKeys,
        decoder: Decoder,
        maxBytes: Int,
        field: String
    ) throws -> String? {
        guard let value = try container.decodeIfPresent(String.self, forKey: key) else {
            return nil
        }
        guard isSafeString(value, maxBytes: maxBytes, allowControls: false) else {
            throw invalid(decoder, "\(field) is invalid")
        }
        return value
    }

    private static func requiredSource(
        _ container: KeyedDecodingContainer<CodingKeys>,
        decoder: Decoder
    ) throws -> String {
        let source = try container.decode(String.self, forKey: .source)
        guard source.utf8.count <= WorkstreamEventSecurityLimits.maxSourceBytes,
              !source.isEmpty,
              source.unicodeScalars.allSatisfy({ scalar in
                  (scalar.value >= 0x30 && scalar.value <= 0x39)
                      || (scalar.value >= 0x41 && scalar.value <= 0x5A)
                      || (scalar.value >= 0x61 && scalar.value <= 0x7A)
                      || scalar == "-" || scalar == "_" || scalar == "."
              }) else {
            throw invalid(decoder, "_source is invalid")
        }
        return source
    }

    private static func isSafeString(
        _ value: String,
        maxBytes: Int,
        allowControls: Bool
    ) -> Bool {
        value.utf8.count <= maxBytes
            && value.unicodeScalars.allSatisfy { scalar in
                allowControls || !CharacterSet.controlCharacters.contains(scalar)
            }
    }

    private static func isBounded(_ context: WorkstreamContext) -> Bool {
        guard context.allowedPrompts.count <= WorkstreamEventSecurityLimits.maxContextPrompts else {
            return false
        }
        let strings = [
            context.lastUserMessage,
            context.assistantPreamble,
            context.planSummary,
            context.toolSummary,
            context.permissionMode,
        ].compactMap { $0 }
        guard strings.allSatisfy({
            isSafeString($0, maxBytes: WorkstreamEventSecurityLimits.maxContextStringBytes, allowControls: true)
        }) else {
            return false
        }
        return context.allowedPrompts.allSatisfy {
            isSafeString($0.tool, maxBytes: WorkstreamEventSecurityLimits.maxToolNameBytes, allowControls: false)
                && isSafeString($0.prompt, maxBytes: WorkstreamEventSecurityLimits.maxContextStringBytes, allowControls: true)
        }
    }

    private static func invalid(_ decoder: Decoder, _ description: String) -> DecodingError {
        DecodingError.dataCorrupted(
            DecodingError.Context(codingPath: decoder.codingPath, debugDescription: description)
        )
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(sessionId, forKey: .sessionId)
        try c.encode(hookEventName, forKey: .hookEventName)
        try c.encode(source, forKey: .source)
        try c.encodeIfPresent(workspaceId, forKey: .workspaceId)
        try c.encodeIfPresent(surfaceId, forKey: .surfaceId)
        try c.encodeIfPresent(transcriptPath, forKey: .transcriptPath)
        try c.encodeIfPresent(cwd, forKey: .cwd)
        try c.encodeIfPresent(toolName, forKey: .toolName)
        try c.encodeIfPresent(isError, forKey: .isError)
        try c.encodeIfPresent(context, forKey: .context)
        try c.encodeIfPresent(requestId, forKey: .requestId)
        try c.encodeIfPresent(ppid, forKey: .ppid)
        try c.encode(receivedAt, forKey: .receivedAt)
        if let extraFieldsJSON,
           case .object(let extra) = AnyJSON(jsonString: extraFieldsJSON) {
            let knownKeys = Set(CodingKeys.allCases.map(\.stringValue))
            var dynamic = encoder.container(keyedBy: JSONDynamicKey.self)
            for (key, value) in extra where !knownKeys.contains(key) {
                guard let codingKey = JSONDynamicKey(stringValue: key) else { continue }
                try dynamic.encode(value, forKey: codingKey)
            }
        }
        if let toolInputJSON {
            let raw = AnyJSON(jsonString: toolInputJSON) ?? .string(toolInputJSON)
            try c.encode(raw, forKey: .toolInputJSON)
        }
    }
}

private struct JSONDynamicKey: CodingKey {
    let stringValue: String
    init?(stringValue: String) { self.stringValue = stringValue }
    var intValue: Int? { nil }
    init?(intValue: Int) { self.stringValue = String(intValue) }
}

/// Recursive AST of opaque JSON values. Used to pass arbitrary
/// `tool_input` shapes through `Codable` without rebuilding the raw
/// bytes ourselves.
private indirect enum AnyJSON: Codable, Sendable, Equatable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([AnyJSON])
    case object([String: AnyJSON])

    /// Stable textual form: valid JSON, object keys sorted so persisted
    /// output is deterministic.
    var asJSONString: String {
        switch self {
        case .null: return "null"
        case .bool(let b): return b ? "true" : "false"
        case .int(let i): return String(i)
        case .double(let d): return String(d)
        case .string(let s): return Self.escapeString(s)
        case .array(let arr):
            return "[" + arr.map { $0.asJSONString }.joined(separator: ",") + "]"
        case .object(let dict):
            let pieces = dict
                .map { (k, v) in "\(Self.escapeString(k)):\(v.asJSONString)" }
                .sorted()
            return "{" + pieces.joined(separator: ",") + "}"
        }
    }

    init?(jsonString: String) {
        guard let data = jsonString.data(using: .utf8),
              data.count <= WorkstreamEventSecurityLimits.maxExtraJSONBytes,
              let value = try? JSONDecoder().decode(AnyJSON.self, from: data) else {
            return nil
        }
        self = value
    }

    private static func escapeString(_ s: String) -> String {
        let data = try? JSONSerialization.data(
            withJSONObject: s, options: [.fragmentsAllowed]
        )
        return data.flatMap { String(data: $0, encoding: .utf8) } ?? "\"\""
    }

    init(from decoder: Decoder) throws {
        guard decoder.codingPath.count <= WorkstreamEventSecurityLimits.maxJSONDepth else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "JSON nesting exceeds event limit"
                )
            )
        }
        if let keyed = try? decoder.container(keyedBy: JSONDynamicKey.self) {
            guard keyed.allKeys.count <= WorkstreamEventSecurityLimits.maxJSONContainerItems else {
                throw DecodingError.dataCorrupted(
                    DecodingError.Context(
                        codingPath: decoder.codingPath,
                        debugDescription: "JSON object is too large"
                    )
                )
            }
            var out: [String: AnyJSON] = [:]
            for key in keyed.allKeys {
                guard key.stringValue.utf8.count <= WorkstreamEventSecurityLimits.maxBindingBytes,
                      !key.stringValue.isEmpty,
                      !key.stringValue.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
                    throw DecodingError.dataCorrupted(
                        DecodingError.Context(
                            codingPath: decoder.codingPath,
                            debugDescription: "JSON object key is invalid"
                        )
                    )
                }
                out[key.stringValue] = try keyed.decode(AnyJSON.self, forKey: key)
            }
            self = .object(out)
            return
        }
        if var unkeyed = try? decoder.unkeyedContainer() {
            guard (unkeyed.count ?? (WorkstreamEventSecurityLimits.maxJSONContainerItems + 1))
                    <= WorkstreamEventSecurityLimits.maxJSONContainerItems else {
                throw DecodingError.dataCorrupted(
                    DecodingError.Context(
                        codingPath: decoder.codingPath,
                        debugDescription: "JSON array is too large"
                    )
                )
            }
            var out: [AnyJSON] = []
            out.reserveCapacity(min(unkeyed.count ?? 0, WorkstreamEventSecurityLimits.maxJSONContainerItems))
            while !unkeyed.isAtEnd {
                out.append(try unkeyed.decode(AnyJSON.self))
            }
            self = .array(out)
            return
        }
        let c = try decoder.singleValueContainer()
        if c.decodeNil() {
            self = .null
            return
        }
        if let b = try? c.decode(Bool.self) { self = .bool(b); return }
        if let i = try? c.decode(Int.self) { self = .int(i); return }
        if let d = try? c.decode(Double.self) {
            guard d.isFinite else {
                throw DecodingError.dataCorruptedError(in: c, debugDescription: "Non-finite JSON number")
            }
            self = .double(d)
            return
        }
        if let s = try? c.decode(String.self) {
            guard s.utf8.count <= WorkstreamEventSecurityLimits.maxJSONStringBytes else {
                throw DecodingError.dataCorruptedError(in: c, debugDescription: "JSON string is too large")
            }
            self = .string(s)
            return
        }
        throw DecodingError.dataCorruptedError(
            in: c, debugDescription: "Unsupported JSON value"
        )
    }

    func encode(to encoder: Encoder) throws {
        switch self {
        case .null:
            var c = encoder.singleValueContainer()
            try c.encodeNil()
        case .bool(let b):
            var c = encoder.singleValueContainer()
            try c.encode(b)
        case .int(let i):
            var c = encoder.singleValueContainer()
            try c.encode(i)
        case .double(let d):
            var c = encoder.singleValueContainer()
            try c.encode(d)
        case .string(let s):
            var c = encoder.singleValueContainer()
            try c.encode(s)
        case .array(let arr):
            var c = encoder.unkeyedContainer()
            for v in arr { try c.encode(v) }
        case .object(let dict):
            var c = encoder.container(keyedBy: JSONDynamicKey.self)
            for (k, v) in dict {
                guard let key = JSONDynamicKey(stringValue: k) else { continue }
                try c.encode(v, forKey: key)
            }
        }
    }
}
