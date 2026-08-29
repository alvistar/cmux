import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Performs the bounded legacy rollout inspection shared by Codex verification
/// requests. The scanner has no retained state; one instance can be reused for
/// every request in a verification batch.
struct CodexLegacyRolloutScanner: Sendable {
    private static let maximumFallbackCandidates = 512
    private static let maximumMatchingCandidates = 32
    private static let maximumScannedEntries = 8_192
    private static let maximumJSONLineBytes = 256 * 1024
    private static let maximumJSONDepth = 64
    private static let maximumJSONTokens = 100_000
    private static let maximumMarkerNodes = 8_192

    enum RolloutRead {
        case metadata(SessionMetadata)
        case readableWithoutMetadata
        case unavailable
    }

    struct SessionMetadata {
        let sessionId: String
        let provenance: AgentResumeEvidenceProvenance
        let originator: String?
        let sourceDescription: String?
        let parentSessionId: String?
    }

    func scan(
        sessionIDs: Set<String>,
        sessionsRoot: URL,
        fileManager: FileManager,
        readBudget: inout CodexSessionResumeVerificationLimits
    ) -> (found: [String: (path: String, metadata: SessionMetadata)], sawUnavailable: Bool) {
        guard !sessionIDs.isEmpty else {
            return (found: [:], sawUnavailable: false)
        }
        guard readBudget.hasRemainingBytes else {
            return (found: [:], sawUnavailable: true)
        }
        guard sessionsRoot.isFileURL,
              Self.isSafeDirectoryPath(sessionsRoot.path),
              let rootValues = try? sessionsRoot.resourceValues(
                  forKeys: [.isDirectoryKey, .isSymbolicLinkKey]
              ),
              rootValues.isDirectory == true,
              rootValues.isSymbolicLink != true,
              let enumerator = fileManager.enumerator(
                  at: sessionsRoot,
                  includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey],
                  options: [.skipsHiddenFiles]
              ) else {
            return (found: [:], sawUnavailable: true)
        }

        var fallbackCandidates: [URL] = []
        var fallbackCandidatesTruncated = false
        var sawUnavailable = false
        var scannedEntries = 0
        var matchingCandidatesBySessionID: [String: Int] = [:]
        var found: [String: (path: String, metadata: SessionMetadata)] = [:]
        while let item = enumerator.nextObject() as? URL {
            if !readBudget.hasRemainingBytes {
                sawUnavailable = true
                break
            }
            scannedEntries += 1
            if scannedEntries > Self.maximumScannedEntries {
                sawUnavailable = true
                break
            }
            guard item.isFileURL,
                  Self.isSafeRolloutPath(item.path),
                  let values = try? item.resourceValues(
                      forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey]
                  ) else { continue }
            if values.isSymbolicLink == true || values.isDirectory == true {
                enumerator.skipDescendants()
                continue
            }
            guard values.isRegularFile == true else { continue }
            let matchingSessionIDs = matchingSessionIDs(
                in: item.lastPathComponent,
                requested: sessionIDs
            )
            if !matchingSessionIDs.isEmpty {
                let eligibleSessionIDs = matchingSessionIDs.filter { sessionID in
                    let count = matchingCandidatesBySessionID[sessionID, default: 0] + 1
                    matchingCandidatesBySessionID[sessionID] = count
                    if count > Self.maximumMatchingCandidates {
                        sawUnavailable = true
                        return false
                    }
                    return true
                }
                guard !eligibleSessionIDs.isEmpty else { continue }
                switch readRollout(
                    atPath: item.path,
                    fileManager: fileManager,
                    readBudget: &readBudget
                ) {
                case .metadata(let metadata):
                    guard sessionIDs.contains(metadata.sessionId) else { break }
                    // A rollout may have been renamed or copied while its
                    // `session_meta.id` stayed authoritative. Keep metadata
                    // matches even when the filename's UUID points at a
                    // different requested record.
                    let count: Int
                    if eligibleSessionIDs.contains(metadata.sessionId) {
                        count = matchingCandidatesBySessionID[metadata.sessionId, default: 0]
                    } else {
                        count = matchingCandidatesBySessionID[metadata.sessionId, default: 0] + 1
                        matchingCandidatesBySessionID[metadata.sessionId] = count
                    }
                    if count <= Self.maximumMatchingCandidates,
                       found[metadata.sessionId] == nil {
                        found[metadata.sessionId] = (item.path, metadata)
                    } else if count > Self.maximumMatchingCandidates {
                        sawUnavailable = true
                    }
                case .unavailable:
                    sawUnavailable = true
                case .readableWithoutMetadata:
                    break
                }
                if !readBudget.hasRemainingBytes {
                    sawUnavailable = true
                }
                if found.count == sessionIDs.count {
                    break
                }
            } else if fallbackCandidates.count < Self.maximumFallbackCandidates {
                fallbackCandidates.append(item)
            } else {
                // A later legacy rollout may contain the requested identity.
                // Once the bounded fallback list drops entries, absence is no
                // longer authoritative for any unresolved request.
                fallbackCandidatesTruncated = true
            }
        }
        guard found.count < sessionIDs.count else {
            return (found: found, sawUnavailable: sawUnavailable)
        }
        for candidate in fallbackCandidates {
            guard readBudget.hasRemainingBytes else {
                sawUnavailable = true
                break
            }
            switch readRollout(
                atPath: candidate.path,
                fileManager: fileManager,
                readBudget: &readBudget
            ) {
            case .metadata(let metadata):
                guard sessionIDs.contains(metadata.sessionId) else { break }
                if found[metadata.sessionId] == nil {
                    found[metadata.sessionId] = (candidate.path, metadata)
                }
            case .unavailable:
                sawUnavailable = true
            case .readableWithoutMetadata:
                break
            }
            if !readBudget.hasRemainingBytes {
                sawUnavailable = true
            }
            if found.count == sessionIDs.count {
                break
            }
        }
        return (
            found: found,
            sawUnavailable: sawUnavailable || fallbackCandidatesTruncated
        )
    }

    private func matchingSessionIDs(
        in filename: String,
        requested: Set<String>
    ) -> [String] {
        // Codex normally uses UUIDs, but older/fixture stores may use another
        // stable identifier. Preserve the original focused `contains` probe;
        // metadata validation below remains the authority for exact identity.
        requested
            .filter { !$0.isEmpty && filename.contains($0) }
            .sorted {
                if $0.count != $1.count { return $0.count > $1.count }
                return $0 < $1
            }
    }

    func readRollout(
        atPath path: String,
        fileManager: FileManager,
        readBudget: inout CodexSessionResumeVerificationLimits
    ) -> RolloutRead {
        guard let maximumBytes = readBudget.allowance(for: path, fileManager: fileManager) else {
            return .unavailable
        }
        let fileSize = (try? fileManager.attributesOfItem(atPath: path))
            .flatMap { $0[.size] as? NSNumber }
            .map(\.int64Value)
        let fileWasTruncated = fileSize.map {
            $0 > Int64(maximumBytes)
                || (maximumBytes == CodexSessionResumeVerificationLimits.maximumRolloutBytes
                    && $0 >= Int64(maximumBytes))
        } == true
        return readRollout(
            atPath: path,
            fileManager: fileManager,
            maximumBytes: maximumBytes,
            fileWasTruncated: fileWasTruncated,
            readBudget: &readBudget
        )
    }

    private func readRollout(
        atPath path: String,
        fileManager: FileManager,
        maximumBytes: Int,
        fileWasTruncated: Bool,
        readBudget: inout CodexSessionResumeVerificationLimits
    ) -> RolloutRead {
        guard let handle = openRegularNonEmptyFile(atPath: path, fileManager: fileManager) else {
            return .unavailable
        }
        defer { try? handle.close() }

        var pending = Data()
        var totalBytes = 0
        var lineCount = 0
        var sawJSON = false
        while totalBytes < maximumBytes, lineCount < CodexSessionResumeVerificationLimits.maximumRolloutLines {
            guard let chunk = try? handle.read(upToCount: min(64 * 1024, maximumBytes - totalBytes)),
                  !chunk.isEmpty else {
                break
            }
            totalBytes += chunk.count
            readBudget.consume(chunk.count)
            pending.append(chunk)
            while let newline = pending.firstIndex(of: 0x0A), lineCount < CodexSessionResumeVerificationLimits.maximumRolloutLines {
                let line = Data(pending[..<newline])
                pending.removeSubrange(...newline)
                lineCount += 1
                if let object = jsonObject(line) {
                    sawJSON = true
                    if let metadata = sessionMetadata(from: object) {
                        return .metadata(metadata)
                    }
                }
            }
        }
        if !pending.isEmpty, let object = jsonObject(pending) {
            sawJSON = true
            if let metadata = sessionMetadata(from: object) {
                return .metadata(metadata)
            }
        }
        if fileWasTruncated && totalBytes >= maximumBytes && !pending.contains(0x0A) {
            // Parse the pending final object before treating a byte-ceiling
            // truncation as an inconclusive read.
            return .unavailable
        }
        return sawJSON ? .readableWithoutMetadata : .unavailable
    }

    func sourceContainsMarker(_ marker: String, in value: Any?) -> Bool {
        let normalizedMarker = marker.lowercased()
        guard !normalizedMarker.isEmpty, let value else { return false }
        var pending: [(value: Any, depth: Int)] = [(value, 0)]
        var visitedNodes = 0
        while let entry = pending.popLast() {
            visitedNodes += 1
            guard visitedNodes <= Self.maximumMarkerNodes,
                  entry.depth <= Self.maximumJSONDepth else { return false }
            if let string = entry.value as? String {
                if string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == normalizedMarker {
                    return true
                }
                continue
            }
            if let dictionary = entry.value as? [String: Any] {
                guard dictionary.count <= Self.maximumMarkerNodes else { return false }
                for (key, child) in dictionary {
                    if key.lowercased() == normalizedMarker { return true }
                    pending.append((child, entry.depth + 1))
                }
            } else if let array = entry.value as? [Any] {
                guard array.count <= Self.maximumMarkerNodes else { return false }
                pending.append(contentsOf: array.map { ($0, entry.depth + 1) })
            }
        }
        return false
    }

    private func sessionMetadata(from object: [String: Any]) -> SessionMetadata? {
        guard object["type"] as? String == "session_meta",
              let payload = object["payload"] as? [String: Any],
              let sessionId = normalized(payload["id"] as? String) else {
            return nil
        }
        let source = payload["source"]
        let sourceDescription = normalized(source as? String)
        let originator = normalized(payload["originator"] as? String)
        let parentSessionId = normalized(payload["parent_thread_id"] as? String)
            ?? normalized(payload["forked_from_id"] as? String)
        let isExec = sourceContainsMarker("exec", in: source)
            || sourceContainsMarker("review", in: source)
            || originator?.lowercased().contains("codex_exec") == true
            || originator?.lowercased().contains("review") == true
        let isSubagent = sourceContainsMarker("subagent", in: source)
            || normalized(payload["thread_source"] as? String)?.lowercased() == "subagent"
        let provenance: AgentResumeEvidenceProvenance
        if isExec {
            provenance = .exec
        } else if isSubagent {
            provenance = .subagent
        } else if sourceContainsMarker("cli", in: source)
                    || sourceContainsMarker("tui", in: source)
                    || sourceContainsMarker("vscode", in: source) {
            provenance = .tui
        } else {
            provenance = .unknown
        }
        return SessionMetadata(
            sessionId: sessionId,
            provenance: provenance,
            originator: originator,
            sourceDescription: sourceDescription,
            parentSessionId: parentSessionId
        )
    }

    private func jsonObject(_ data: Data) -> [String: Any]? {
        guard !data.isEmpty,
              data.count <= Self.maximumJSONLineBytes,
              isBoundedJSON(data) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private func openRegularNonEmptyFile(atPath path: String, fileManager: FileManager) -> FileHandle? {
        guard Self.isSafeRolloutPath(path),
              let attributes = try? fileManager.attributesOfItem(atPath: path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? NSNumber,
              size.int64Value > 0 else { return nil }
#if canImport(Darwin)
        let descriptor = Darwin.open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { return nil }
        var info = stat()
        guard Darwin.fstat(descriptor, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size > 0 else {
            Darwin.close(descriptor)
            return nil
        }
        let flags = Darwin.fcntl(descriptor, F_GETFL, 0)
        guard flags >= 0,
              Darwin.fcntl(descriptor, F_SETFL, flags & ~O_NONBLOCK) >= 0 else {
            Darwin.close(descriptor)
            return nil
        }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
#else
        return FileHandle(forReadingAtPath: path)
#endif
    }

    private static func isSafeDirectoryPath(_ path: String) -> Bool {
        !path.isEmpty
            && path.hasPrefix("/")
            && path.utf8.count <= CodexSessionResumeVerificationLimits.maximumPathBytes
            && !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    }

    private static func isSafeRolloutPath(_ path: String) -> Bool {
        isSafeDirectoryPath(path)
            && URL(fileURLWithPath: path).pathExtension.lowercased() == "jsonl"
    }

    private func isBoundedJSON(_ data: Data) -> Bool {
        var stack: [UInt8] = []
        var inString = false
        var escaped = false
        var unicodeDigits = 0
        var tokens = 0
        for byte in data {
            if inString {
                if unicodeDigits > 0 {
                    guard Self.isHex(byte) else { return false }
                    unicodeDigits -= 1
                } else if escaped {
                    guard byte == 0x75 || byte == 0x22 || byte == 0x5C || byte == 0x2F
                        || byte == 0x62 || byte == 0x66 || byte == 0x6E || byte == 0x72 || byte == 0x74 else {
                        return false
                    }
                    if byte == 0x75 { unicodeDigits = 4 }
                    escaped = false
                } else if byte == 0x5C {
                    escaped = true
                } else if byte == 0x22 {
                    inString = false
                } else {
                    guard byte >= 0x20 else { return false }
                }
                continue
            }
            switch byte {
            case 0x22:
                inString = true
            case 0x7B, 0x5B:
                stack.append(byte)
                guard stack.count <= Self.maximumJSONDepth else { return false }
            case 0x7D, 0x5D:
                guard let opener = stack.popLast(),
                      (opener == 0x7B && byte == 0x7D) || (opener == 0x5B && byte == 0x5D) else {
                    return false
                }
            case 0x20, 0x09, 0x0A, 0x0D:
                continue
            default:
                break
            }
            tokens += 1
            guard tokens <= Self.maximumJSONTokens else { return false }
        }
        return !inString && !escaped && unicodeDigits == 0 && stack.isEmpty
    }

    private static func isHex(_ byte: UInt8) -> Bool {
        (byte >= 0x30 && byte <= 0x39)
            || (byte >= 0x41 && byte <= 0x46)
            || (byte >= 0x61 && byte <= 0x66)
    }

    private func normalized(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            return nil
        }
        return value
    }
}
