import Foundation

extension WorkstreamQuestionPrompt {
    private static let maximumInputBytes = WorkstreamContextSecurityLimits.maxRawPlanBytes

    /// Parses Claude-style nested question input and the legacy flat question shape.
    ///
    /// - Parameter toolInputJSON: The serialized tool input, if present.
    /// - Returns: Parsed prompts, or an empty array when the input is absent or invalid.
    public static func parse(toolInputJSON: String?) -> [WorkstreamQuestionPrompt] {
        guard let toolInputJSON,
              toolInputJSON.utf8.count <= maximumInputBytes,
              let data = toolInputJSON.data(using: .utf8),
              WorkstreamJSONGuard.isBounded(data, maximumBytes: maximumInputBytes),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [] }

        if let questions = root["questions"] as? [[String: Any]] {
            return questions.prefix(WorkstreamContextSecurityLimits.maxQuestionCount)
                .enumerated().map { index, question in
                makeParsedQuestion(from: question, fallbackId: "q\(index)")
            }
        }
        return [makeParsedQuestion(from: root, fallbackId: "q0")]
    }

    private static func makeParsedQuestion(
        from dictionary: [String: Any],
        fallbackId: String
    ) -> WorkstreamQuestionPrompt {
        let header = bounded(dictionary["header"] as? String)
            ?? bounded(dictionary["title"] as? String)
        let prompt = bounded(dictionary["question"] as? String)
            ?? bounded(dictionary["prompt"] as? String)
            ?? ""
        let multiSelect = (dictionary["multiSelect"] as? Bool)
            ?? (dictionary["multi_select"] as? Bool)
            ?? false
        let rawOptions = dictionary["options"] as? [Any] ?? []
        let options = rawOptions.prefix(WorkstreamContextSecurityLimits.maxOptionCount)
            .enumerated().compactMap { index, raw -> WorkstreamQuestionOption? in
            if let label = raw as? String {
                guard let label = bounded(label, maxBytes: WorkstreamContextSecurityLimits.maxOptionLabelBytes) else {
                    return nil
                }
                return WorkstreamQuestionOption(id: "opt\(index)", label: label)
            }
            guard let option = raw as? [String: Any] else { return nil }
            let id = bounded(option["id"] as? String, maxBytes: WorkstreamContextSecurityLimits.maxIdentifierBytes)
                ?? "opt\(index)"
            let label = bounded(option["label"] as? String, maxBytes: WorkstreamContextSecurityLimits.maxOptionLabelBytes)
                ?? bounded(option["title"] as? String, maxBytes: WorkstreamContextSecurityLimits.maxOptionLabelBytes)
                ?? id
            let description = bounded(option["description"] as? String, maxBytes: WorkstreamContextSecurityLimits.maxOptionLabelBytes)
                ?? bounded(option["detail"] as? String, maxBytes: WorkstreamContextSecurityLimits.maxOptionLabelBytes)
            return WorkstreamQuestionOption(id: id, label: label, description: description)
        }
        return WorkstreamQuestionPrompt(
            id: bounded(dictionary["id"] as? String, maxBytes: WorkstreamContextSecurityLimits.maxIdentifierBytes)
                ?? fallbackId,
            header: header,
            prompt: prompt,
            multiSelect: multiSelect,
            options: options
        )
    }

    private static func bounded(_ value: String?, maxBytes: Int = WorkstreamContextSecurityLimits.maxStringBytes) -> String? {
        guard let value,
              !value.unicodeScalars.contains(where: { scalar in
                  CharacterSet.controlCharacters.contains(scalar)
                      && scalar.value != 0x09
                      && scalar.value != 0x0A
                      && scalar.value != 0x0D
              }) else {
            return nil
        }
        let result = WorkstreamContextSecurityLimits.boundedTrimmed(value, maxBytes: maxBytes)
        return result.isEmpty ? nil : result
    }
}
