import Foundation
import Testing

@testable import CmuxAgentChat

@Suite("Terminal artifact authorization snapshots")
struct TerminalArtifactAuthorizationStoreTests {
    @Test("a listed path remains authorized after it scrolls off screen")
    func listedPathSurvivesLiveScreenChange() async {
        let listedPath = "/safe/report.txt"
        let scanScope = TerminalArtifactScope(
            terminalText: "open \(listedPath)",
            workingDirectory: "/safe",
            resolver: FakeResolver(files: [listedPath])
        )
        let listedPaths = Set(scanScope.artifactPaths())
        let liveScopeAfterScroll = TerminalArtifactScope(
            terminalText: "prompt with no artifact path",
            workingDirectory: "/safe",
            resolver: FakeResolver(files: [listedPath])
        )
        let store = TerminalArtifactAuthorizationStore(
            timeToLive: 60,
            maximumGenerationsPerSurface: 2
        )
        let scannedAt = Date(timeIntervalSince1970: 100)

        await store.record(
            workspaceID: "workspace",
            surfaceID: "surface",
            canonicalPaths: listedPaths,
            at: scannedAt
        )
        let snapshotPaths = await store.authorizedPaths(
            workspaceID: "workspace",
            surfaceID: "surface",
            at: scannedAt.addingTimeInterval(30)
        )
        let snapshotScope = ChatArtifactScope(
            referencedPaths: snapshotPaths,
            resolver: FakeResolver(files: [listedPath])
        )

        #expect(liveScopeAfterScroll.canonicalPath(for: listedPath) == nil)
        #expect(snapshotScope.canonicalFilePath(for: listedPath) == listedPath)
    }

    @Test("authorization is bounded by TTL and retained generations")
    func boundedLifetimeAndGenerations() async {
        let store = TerminalArtifactAuthorizationStore(
            timeToLive: 60,
            maximumGenerationsPerSurface: 2
        )
        let start = Date(timeIntervalSince1970: 100)

        await store.record(
            workspaceID: "workspace",
            surfaceID: "surface",
            canonicalPaths: ["/safe/one.txt"],
            at: start
        )
        await store.record(
            workspaceID: "workspace",
            surfaceID: "surface",
            canonicalPaths: ["/safe/two.txt"],
            at: start.addingTimeInterval(1)
        )
        await store.record(
            workspaceID: "workspace",
            surfaceID: "surface",
            canonicalPaths: ["/safe/three.txt"],
            at: start.addingTimeInterval(2)
        )

        #expect(await store.authorizedPaths(
            workspaceID: "workspace",
            surfaceID: "surface",
            at: start.addingTimeInterval(30)
        ) == ["/safe/two.txt", "/safe/three.txt"])
        #expect(await store.authorizedPaths(
            workspaceID: "workspace",
            surfaceID: "surface",
            at: start.addingTimeInterval(63)
        ).isEmpty)
    }

    @Test("malformed identifiers and dates do not create grants")
    func malformedInputsAreRejected() async {
        let store = TerminalArtifactAuthorizationStore()
        let oversizedID = String(repeating: "x", count: 257)
        let validDate = Date(timeIntervalSince1970: 100)

        await store.record(
            workspaceID: oversizedID,
            surfaceID: "surface",
            canonicalPaths: ["/safe/oversized-id.txt"],
            at: validDate
        )
        await store.record(
            workspaceID: "workspace\u{0}suffix",
            surfaceID: "surface",
            canonicalPaths: ["/safe/control.txt"],
            at: validDate
        )
        await store.record(
            workspaceID: "workspace",
            surfaceID: "surface",
            canonicalPaths: ["/safe/non-finite-date.txt"],
            at: Date(timeIntervalSince1970: .nan)
        )

        #expect(await store.authorizedPaths(
            workspaceID: oversizedID,
            surfaceID: "surface",
            at: validDate
        ).isEmpty)
        #expect(await store.authorizedPaths(
            workspaceID: "workspace\u{0}suffix",
            surfaceID: "surface",
            at: validDate
        ).isEmpty)
        #expect(await store.authorizedPaths(
            workspaceID: "workspace",
            surfaceID: "surface",
            at: validDate
        ).isEmpty)
    }

    @Test("authorization retains only safe bounded paths")
    func unsafePathsAreFiltered() async {
        let store = TerminalArtifactAuthorizationStore()
        await store.record(
            workspaceID: "workspace",
            surfaceID: "surface",
            canonicalPaths: [
                "/safe/ok.txt",
                "relative.txt",
                String(repeating: "p", count: 4 * 1024 + 1),
                "/safe/control\u{0}.txt",
            ],
            at: Date(timeIntervalSince1970: 100)
        )

        #expect(await store.authorizedPaths(
            workspaceID: "workspace",
            surfaceID: "surface",
            at: Date(timeIntervalSince1970: 101)
        ) == ["/safe/ok.txt"])
    }

    @Test("authorization union remains bounded across full generations")
    func unionIsBounded() async {
        let store = TerminalArtifactAuthorizationStore(
            timeToLive: 60,
            maximumGenerationsPerSurface: 4
        )
        let start = Date(timeIntervalSince1970: 100)
        for generation in 0..<4 {
            let paths = Set((0..<4_096).map { index in
                "/safe/g\(generation)-\(index).txt"
            })
            await store.record(
                workspaceID: "workspace",
                surfaceID: "surface",
                canonicalPaths: paths,
                at: start.addingTimeInterval(TimeInterval(generation))
            )
        }

        let paths = await store.authorizedPaths(
            workspaceID: "workspace",
            surfaceID: "surface",
            at: start.addingTimeInterval(1)
        )
        #expect(paths.count == 16_384)
    }

    private struct FakeResolver: ChatArtifactScope.FileSystemResolving {
        let files: Set<String>

        func resolveSymlinks(of path: String) -> String? {
            (path as NSString).standardizingPath
        }

        func isDirectory(_ path: String) -> Bool? {
            files.contains(path) ? false : nil
        }
    }
}
