import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Append-only JSONL persistence for `WorkstreamItem`. One item per line,
/// bounded to a fixed file and line size. The in-memory ring buffer on
/// `WorkstreamStore` is still the working-set cap; this layer exists for
/// restart recovery and a bounded audit trail.
///
/// Writes are serialized through an actor so the store can fire them off
/// without awaiting disk IO; reads happen on the caller's executor since
/// load runs once per process at launch.
public actor WorkstreamPersistence {
    /// Maximum encoded bytes in one persisted JSON line (excluding newline).
    public static let maximumLineBytes = 8 * 1024 * 1024
    /// Maximum total bytes retained by the audit file.
    public static let maximumFileBytes = 64 * 1024 * 1024
    /// Maximum bytes scanned backwards for one page request.
    public static let maximumScanBytes = 8 * 1024 * 1024
    /// Maximum rows returned by one page request.
    public static let maximumPageLimit = 1_024

    public struct Page: Sendable, Equatable {
        public let items: [WorkstreamItem]
        public let hasMoreBefore: Bool
        public let startOffset: UInt64?

        public init(
            items: [WorkstreamItem],
            hasMoreBefore: Bool,
            startOffset: UInt64?
        ) {
            self.items = items
            self.hasMoreBefore = hasMoreBefore
            self.startOffset = startOffset
        }
    }

    private let fileURL: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private var handle: FileHandle?

    public init(fileURL: URL) {
        self.fileURL = fileURL
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        self.encoder = enc
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        self.decoder = dec
    }

    /// Default JSONL path in the user's cmuxterm state directory.
    public static func defaultFileURL() -> URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home
            .appendingPathComponent(".cmuxterm", isDirectory: true)
            .appendingPathComponent("workstream.jsonl", isDirectory: false)
    }

    /// Appends a single item as a JSON line. Creates the file and parent
    /// directory lazily on first write.
    public func append(_ item: WorkstreamItem) throws {
        let data = try encoder.encode(item.redactedForPersistence())
        guard data.count <= Self.maximumLineBytes else {
            throw WorkstreamPersistenceError.lineTooLarge
        }
        var line = data
        line.append(0x0A) // "\n"
        let fh = try handleForWriting()
        let offset = try fh.seekToEnd()
        guard offset <= UInt64(Self.maximumFileBytes),
              line.count <= Self.maximumFileBytes - Int(clamping: offset) else {
            throw WorkstreamPersistenceError.fileTooLarge
        }
        try fh.write(contentsOf: line)
    }

    /// Loads the last `limit` items from the file. Order in the returned
    /// array is oldest-first. Missing file returns empty.
    public func loadRecent(limit: Int) throws -> [WorkstreamItem] {
        try loadPage(endingBefore: nil, limit: limit).items
    }

    /// Loads up to `limit` items ending before `endOffset`. Order in the
    /// returned array is oldest-first. `startOffset` can be passed back
    /// as `endOffset` to page older history without depending on line
    /// counts, which keeps the cursor stable while new rows are appended.
    public func loadPage(
        endingBefore endOffset: UInt64? = nil,
        limit: Int
    ) throws -> Page {
        guard limit > 0 else {
            return Page(items: [], hasMoreBefore: false, startOffset: nil)
        }
        let boundedLimit = min(limit, Self.maximumPageLimit)
        let fh: FileHandle
        do {
            fh = try handleForReading()
        } catch WorkstreamPersistenceError.fileMissing {
            return Page(items: [], hasMoreBefore: false, startOffset: nil)
        }
        defer { try? fh.close() }
        var metadata = stat()
        guard fstat(fh.fileDescriptor, &metadata) == 0,
              (metadata.st_mode & S_IFMT) == S_IFREG,
              metadata.st_size >= 0,
              metadata.st_size <= off_t(Self.maximumFileBytes) else {
            throw WorkstreamPersistenceError.invalidFile
        }
        let fileSize = try fh.seekToEnd()
        let pageEnd = min(endOffset ?? fileSize, fileSize)
        guard fileSize > 0, pageEnd > 0 else {
            return Page(items: [], hasMoreBefore: false, startOffset: nil)
        }

        let chunkSize = 64 * 1024
        var offset = pageEnd
        var scannedBytes = 0
        var tail = Data()
        var lineRanges: [(range: Range<Int>, startOffset: UInt64)] = []
        while offset > 0, scannedBytes < Self.maximumScanBytes {
            let readSize = min(
                chunkSize,
                min(Int(clamping: offset), Self.maximumScanBytes - scannedBytes)
            )
            guard readSize > 0 else { break }
            offset -= UInt64(readSize)
            scannedBytes += readSize
            try fh.seek(toOffset: offset)
            guard let chunk = try fh.read(upToCount: readSize), !chunk.isEmpty else {
                break
            }
            tail.insert(contentsOf: chunk, at: 0)
            lineRanges = Self.lineRanges(
                in: tail,
                baseOffset: offset,
                maximumLineBytes: Self.maximumLineBytes,
                maximumRanges: boundedLimit + 1
            )
            if lineRanges.count > boundedLimit {
                break
            }
        }

        if lineRanges.isEmpty {
            lineRanges = Self.lineRanges(
                in: tail,
                baseOffset: offset,
                maximumLineBytes: Self.maximumLineBytes,
                maximumRanges: boundedLimit + 1
            )
        }
        let selectedRanges = lineRanges.suffix(boundedLimit)
        var out: [WorkstreamItem] = []
        out.reserveCapacity(selectedRanges.count)
        for lineRange in selectedRanges {
            let slice = tail.subdata(in: lineRange.range)
            if let item = try? decoder.decode(WorkstreamItem.self, from: slice) {
                out.append(item)
            }
            // Malformed lines are dropped silently; the audit log is
            // append-only and we don't want a corrupt row to block startup.
        }
        let startOffset = selectedRanges.first?.startOffset
        return Page(
            items: out,
            hasMoreBefore: (startOffset ?? 0) > 0,
            startOffset: startOffset
        )
    }

    /// Truncates the JSONL file. Used by `cmux feed clear`.
    public func clear() throws {
        if let fh = handle {
            try fh.close()
        }
        handle = nil
        try unlinkBackingFileIfPresent()
    }

    private func handleForWriting() throws -> FileHandle {
        if let handle { return handle }
        let fm = FileManager.default
        guard isSafeFileURL(fileURL) else {
            throw WorkstreamPersistenceError.invalidFile
        }
        try fm.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        #if canImport(Darwin)
        let descriptor = Darwin.open(
            fileURL.path,
            O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC | O_NOFOLLOW,
            mode_t(S_IRUSR | S_IWUSR)
        )
        guard descriptor >= 0 else {
            throw WorkstreamPersistenceError.invalidFile
        }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0,
              (metadata.st_mode & S_IFMT) == S_IFREG,
              metadata.st_nlink == 1,
              metadata.st_size >= 0,
              metadata.st_size <= off_t(Self.maximumFileBytes),
              fchmod(descriptor, mode_t(S_IRUSR | S_IWUSR)) == 0 else {
            close(descriptor)
            throw WorkstreamPersistenceError.invalidFile
        }
        let fh = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        #else
        if !fm.fileExists(atPath: fileURL.path) {
            fm.createFile(atPath: fileURL.path, contents: nil)
        }
        let fh = try FileHandle(forWritingTo: fileURL)
        #endif
        handle = fh
        return fh
    }

    private func handleForReading() throws -> FileHandle {
        guard isSafeFileURL(fileURL) else {
            throw WorkstreamPersistenceError.invalidFile
        }
        #if canImport(Darwin)
        let descriptor = Darwin.open(fileURL.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else {
            if errno == ENOENT {
                throw WorkstreamPersistenceError.fileMissing
            }
            throw WorkstreamPersistenceError.invalidFile
        }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        #else
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            throw WorkstreamPersistenceError.fileMissing
        }
        return try FileHandle(forReadingFrom: fileURL)
        #endif
    }

    private func unlinkBackingFileIfPresent() throws {
        #if canImport(Darwin)
        guard isSafeFileURL(fileURL) else {
            throw WorkstreamPersistenceError.invalidFile
        }
        guard Darwin.unlink(fileURL.path) == 0 else {
            if errno == ENOENT { return }
            throw WorkstreamPersistenceError.invalidFile
        }
        #else
        do {
            try FileManager.default.removeItem(at: fileURL)
        } catch {
            let nsError = error as NSError
            if nsError.domain == NSCocoaErrorDomain, nsError.code == NSFileNoSuchFileError {
                return
            }
            throw error
        }
        #endif
    }

    private func isSafeFileURL(_ url: URL) -> Bool {
        url.isFileURL
            && url.path.hasPrefix("/")
            && url.path.utf8.count <= 4 * 1024
            && !url.path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
            && !url.lastPathComponent.isEmpty
            && url.lastPathComponent != "."
            && url.lastPathComponent != ".."
    }

    private static func lineRanges(
        in data: Data,
        baseOffset: UInt64,
        maximumLineBytes: Int,
        maximumRanges: Int
    ) -> [(range: Range<Int>, startOffset: UInt64)] {
        var ranges: [(range: Range<Int>, startOffset: UInt64)] = []
        ranges.reserveCapacity(min(maximumRanges, 128))
        var lineStart = 0
        for (idx, byte) in data.enumerated() {
            guard byte == 0x0A else { continue }
            if lineStart < idx, idx - lineStart <= maximumLineBytes {
                ranges.append(
                    (
                        range: lineStart..<idx,
                        startOffset: baseOffset + UInt64(lineStart)
                    )
                )
                if ranges.count > maximumRanges {
                    ranges.removeFirst()
                }
            }
            lineStart = idx + 1
        }
        if lineStart < data.count,
           data.count - lineStart <= maximumLineBytes {
            ranges.append(
                (
                    range: lineStart..<data.count,
                    startOffset: baseOffset + UInt64(lineStart)
                )
            )
            if ranges.count > maximumRanges {
                ranges.removeFirst()
            }
        }
        return ranges
    }
}

/// Errors raised when the bounded JSONL persistence contract is violated.
public enum WorkstreamPersistenceError: Error, Equatable, Sendable {
    case fileMissing
    case invalidFile
    case lineTooLarge
    case fileTooLarge
}

private extension WorkstreamItem {
    func redactedForPersistence() -> WorkstreamItem {
        var copy = self
        copy.payload = payload.redactedForPersistence()
        return copy
    }
}

private extension WorkstreamPayload {
    func redactedForPersistence() -> WorkstreamPayload {
        switch self {
        case .permissionRequest(let requestId, let toolName, let toolInputJSON, let pattern):
            return .permissionRequest(
                requestId: requestId,
                toolName: toolName,
                toolInputJSON: WorkstreamPersistenceRedactor.redactToolInputJSON(toolInputJSON),
                pattern: pattern
            )
        case .toolUse(let toolName, let toolInputJSON):
            return .toolUse(
                toolName: toolName,
                toolInputJSON: WorkstreamPersistenceRedactor.redactToolInputJSON(toolInputJSON)
            )
        case .toolResult(let toolName, let resultJSON, let isError):
            return .toolResult(
                toolName: toolName,
                resultJSON: WorkstreamPersistenceRedactor.redactToolInputJSON(resultJSON),
                isError: isError
            )
        default:
            return self
        }
    }
}

private enum WorkstreamPersistenceRedactor {
    private static let sensitiveFragments = [
        "token",
        "secret",
        "password",
        "passwd",
        "api_key",
        "apikey",
        "access_key",
        "private_key",
        "authorization",
        "cookie",
        "credential",
        "env",
    ]

    static func redactToolInputJSON(_ input: String) -> String {
        guard input.utf8.count <= WorkstreamPersistence.maximumLineBytes else {
            return "<omitted>"
        }
        guard let data = input.data(using: .utf8),
              WorkstreamJSONGuard.isBounded(
                data,
                maximumBytes: WorkstreamPersistence.maximumLineBytes
              ),
              let value = try? JSONSerialization.jsonObject(
                with: data,
                options: [.fragmentsAllowed]
              )
        else {
            return redactString(input)
        }

        let redacted = redactJSONValue(value, key: nil)
        guard JSONSerialization.isValidJSONObject(redacted) || redacted is String
        else { return redactString(input) }
        guard let out = try? JSONSerialization.data(
            withJSONObject: redacted,
            options: [.fragmentsAllowed, .sortedKeys]
        ),
              let string = String(data: out, encoding: .utf8)
        else { return redactString(input) }
        return string
    }

    private static func redactJSONValue(_ value: Any, key: String?) -> Any {
        if let key, isSensitiveKey(key) {
            return "<redacted>"
        }
        if let dict = value as? [String: Any] {
            var out: [String: Any] = [:]
            for (k, v) in dict {
                out[k] = redactJSONValue(v, key: k)
            }
            return out
        }
        if let array = value as? [Any] {
            return array.map { redactJSONValue($0, key: nil) }
        }
        if let string = value as? String {
            return redactString(string)
        }
        return value
    }

    private static func isSensitiveKey(_ key: String) -> Bool {
        let normalized = key
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
        return sensitiveFragments.contains { normalized.contains($0) }
    }

    private static func redactString(_ string: String) -> String {
        var out = string
        let homePath = FileManager.default.homeDirectoryForCurrentUser.path
        if !homePath.isEmpty {
            out = out.replacingOccurrences(of: homePath, with: "~")
        }
        return redactEnvironmentAssignments(in: out)
    }

    private static func redactEnvironmentAssignments(in string: String) -> String {
        let pattern = #"(?i)\b([A-Z_][A-Z0-9_]*(TOKEN|SECRET|PASSWORD|PASSWD|API[_-]?KEY|ACCESS[_-]?KEY|PRIVATE[_-]?KEY|AUTHORIZATION|COOKIE|CREDENTIAL)[A-Z0-9_]*)=("[^"]*"|'[^']*'|[^\s]+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return string
        }
        var out = string
        let range = NSRange(out.startIndex..<out.endIndex, in: out)
        for match in regex.matches(in: out, range: range).reversed() {
            guard match.numberOfRanges >= 4,
                  let valueRange = Range(match.range(at: 3), in: out)
            else { continue }
            out.replaceSubrange(valueRange, with: "<redacted>")
        }
        return out
    }
}
