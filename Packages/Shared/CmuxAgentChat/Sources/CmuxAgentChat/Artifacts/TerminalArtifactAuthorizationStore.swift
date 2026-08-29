import Foundation

/// Retains bounded terminal-scan generations for subsequent artifact reads.
public actor TerminalArtifactAuthorizationStore {
    private struct SurfaceKey: Hashable {
        let workspaceID: String
        let surfaceID: String
    }

    private typealias Generation = (
        ordinal: UInt64,
        canonicalPaths: Set<String>,
        expiresAt: Date
    )

    /// IDs normally come from UUIDs. Keep malformed RPC values from becoming
    /// large dictionary keys or consuming the store's bounded surface slots.
    private static let maximumIdentifierBytes = 256
    /// A normal terminal scan returns at most 200 rows. Retain a larger hard
    /// ceiling for alternate callers without allowing an unbounded Set to be
    /// held by every generation.
    private static let maximumAuthorizedPathCount = 4_096
    /// Keep the union returned to a caller bounded even when all retained
    /// generations are full.
    private static let maximumAuthorizedUnionPathCount = 16_384
    private static let maximumPathBytes = 4 * 1024
    private static let maximumGenerations = 64
    private static let maximumSurfaces = 1_024

    private let timeToLive: TimeInterval
    private let maximumGenerationsPerSurface: Int
    private let maximumSurfaceCount: Int
    private var generationsBySurfaceKey: [SurfaceKey: [Generation]] = [:]
    private var nextOrdinalBySurfaceKey: [SurfaceKey: UInt64] = [:]
    private var lastAccessBySurfaceKey: [SurfaceKey: Date] = [:]

    /// Creates a bounded authorization store.
    ///
    /// - Parameters:
    ///   - timeToLive: Lifetime of each scan generation in seconds.
    ///   - maximumGenerationsPerSurface: Maximum concurrent listings retained for one surface.
    ///   - maximumSurfaceCount: Maximum terminal surfaces retained at once.
    public init(
        timeToLive: TimeInterval = 10 * 60,
        maximumGenerationsPerSurface: Int = 4,
        maximumSurfaceCount: Int = 64
    ) {
        self.timeToLive = timeToLive.isFinite ? min(max(1, timeToLive), 24 * 60 * 60) : 10 * 60
        self.maximumGenerationsPerSurface = min(
            max(1, maximumGenerationsPerSurface),
            Self.maximumGenerations
        )
        self.maximumSurfaceCount = min(
            max(1, maximumSurfaceCount),
            Self.maximumSurfaces
        )
    }

    /// Records one canonical terminal-scan generation.
    ///
    /// - Parameters:
    ///   - workspaceID: Workspace containing the scanned terminal.
    ///   - surfaceID: Scanned terminal surface.
    ///   - canonicalPaths: Canonical paths returned to the listing client.
    ///   - date: Scan completion time.
    public func record(
        workspaceID: String,
        surfaceID: String,
        canonicalPaths: Set<String>,
        at date: Date = Date()
    ) {
        guard let key = validSurfaceKey(workspaceID: workspaceID, surfaceID: surfaceID),
              date.timeIntervalSinceReferenceDate.isFinite else {
            return
        }
        purgeExpired(at: date)
        let ordinal = (nextOrdinalBySurfaceKey[key] ?? 0) &+ 1
        nextOrdinalBySurfaceKey[key] = ordinal
        var generations = generationsBySurfaceKey[key] ?? []
        generations.append((
            ordinal: ordinal,
            canonicalPaths: Set(
                canonicalPaths.lazy
                    .filter { path in
                        path.hasPrefix("/")
                            && path.utf8.count <= Self.maximumPathBytes
                            && !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
                    }
                    .prefix(Self.maximumAuthorizedPathCount)
            ),
            expiresAt: date.addingTimeInterval(timeToLive)
        ))
        if generations.count > maximumGenerationsPerSurface {
            generations.removeFirst(generations.count - maximumGenerationsPerSurface)
        }
        generationsBySurfaceKey[key] = generations
        lastAccessBySurfaceKey[key] = date
        evictLeastRecentSurfacesIfNeeded()
    }

    /// Returns the union of unexpired scan generations for one terminal.
    ///
    /// - Parameters:
    ///   - workspaceID: Workspace containing the terminal.
    ///   - surfaceID: Terminal surface being read.
    ///   - date: Read time used for deterministic expiry.
    /// - Returns: Canonical paths listed by retained scan generations.
    public func authorizedPaths(
        workspaceID: String,
        surfaceID: String,
        at date: Date = Date()
    ) -> Set<String> {
        guard let key = validSurfaceKey(workspaceID: workspaceID, surfaceID: surfaceID),
              date.timeIntervalSinceReferenceDate.isFinite else {
            return []
        }
        purgeExpired(at: date)
        guard let generations = generationsBySurfaceKey[key] else { return [] }
        lastAccessBySurfaceKey[key] = date
        var result = Set<String>()
        result.reserveCapacity(min(
            Self.maximumAuthorizedUnionPathCount,
            generations.reduce(into: 0) { partialResult, generation in
                partialResult += generation.canonicalPaths.count
            }
        ))
        for generation in generations {
            for path in generation.canonicalPaths {
                result.insert(path)
                if result.count >= Self.maximumAuthorizedUnionPathCount {
                    return result
                }
            }
        }
        return result
    }

    private func validSurfaceKey(workspaceID: String, surfaceID: String) -> SurfaceKey? {
        guard !workspaceID.isEmpty,
              !surfaceID.isEmpty,
              workspaceID.utf8.count <= Self.maximumIdentifierBytes,
              surfaceID.utf8.count <= Self.maximumIdentifierBytes,
              !workspaceID.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              !surfaceID.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            return nil
        }
        return SurfaceKey(workspaceID: workspaceID, surfaceID: surfaceID)
    }

    private func purgeExpired(at date: Date) {
        for key in Array(generationsBySurfaceKey.keys) {
            let retained = generationsBySurfaceKey[key, default: []]
                .filter { $0.expiresAt > date }
            if retained.isEmpty {
                generationsBySurfaceKey.removeValue(forKey: key)
                nextOrdinalBySurfaceKey.removeValue(forKey: key)
                lastAccessBySurfaceKey.removeValue(forKey: key)
            } else {
                generationsBySurfaceKey[key] = retained
            }
        }
    }

    private func evictLeastRecentSurfacesIfNeeded() {
        while generationsBySurfaceKey.count > maximumSurfaceCount,
              let oldestKey = lastAccessBySurfaceKey.min(by: { $0.value < $1.value })?.key {
            generationsBySurfaceKey.removeValue(forKey: oldestKey)
            nextOrdinalBySurfaceKey.removeValue(forKey: oldestKey)
            lastAccessBySurfaceKey.removeValue(forKey: oldestKey)
        }
    }
}
