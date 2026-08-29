import Foundation

/// Stable transcript sort key carried between gallery pages.
public struct ChatArtifactGalleryCursor: Sendable, Equatable, Codable {
    private static let maximumTokenBytes = 64 * 1024
    private static let maximumGenerationBytes = 256
    private static let maximumPathBytes = 4 * 1024

    /// Snapshot generation that emitted the cursor.
    public let generation: String
    /// Last-reference sequence of the page's final row.
    public let seq: Int
    /// Path tie-breaker of the page's final row.
    public let path: String
    let createdOffset: Int?
    let attachedOffset: Int?
    let referencedOffset: Int?

    /// Creates a stable cursor.
    public init(generation: String, seq: Int, path: String) {
        self.generation = generation
        self.seq = seq
        self.path = path
        createdOffset = nil
        attachedOffset = nil
        referencedOffset = nil
    }

    init(
        generation: String,
        seq: Int,
        path: String,
        createdOffset: Int,
        attachedOffset: Int,
        referencedOffset: Int
    ) {
        self.generation = generation
        self.seq = seq
        self.path = path
        self.createdOffset = createdOffset
        self.attachedOffset = attachedOffset
        self.referencedOffset = referencedOffset
    }

    /// Encodes this cursor as an opaque RPC token.
    public func token() throws -> String {
        try JSONEncoder().encode(self).base64EncodedString()
    }

    /// Decodes an opaque RPC token.
    public init?(token: String) {
        guard token.utf8.count <= Self.maximumTokenBytes,
              let data = Data(base64Encoded: token),
              data.count <= Self.maximumTokenBytes,
              let decoded = try? JSONDecoder().decode(Self.self, from: data),
              decoded.isValid else {
            return nil
        }
        self = decoded
    }

    private var isValid: Bool {
        guard !generation.isEmpty,
              generation.utf8.count <= Self.maximumGenerationBytes,
              path.utf8.count <= Self.maximumPathBytes,
              !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              seq >= 0 else {
            return false
        }
        for offset in [createdOffset, attachedOffset, referencedOffset].compactMap({ $0 }) {
            guard offset >= 0 else { return false }
        }
        return true
    }
}
