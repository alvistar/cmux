import Foundation
import Darwin
import Testing

@testable import CmuxSettings

@Suite struct SecretFileStoreTests {
    private func tempDir() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-secret-store-\(UUID().uuidString)", isDirectory: true)
    }

    private let key = SecretFileKey(id: "automation.socketPassword", fileName: "socket-control-password")

    @Test func returnsDefaultWhenAbsent() async throws {
        let store = SecretFileStore(baseDirectory: tempDir())
        #expect(try await store.value(for: key) == "")
        #expect(await store.hasValue(for: key) == false)
    }

    @Test func setLoadResetRoundTrip() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SecretFileStore(baseDirectory: dir)

        try await store.set("hunter2", for: key)
        #expect(try await store.value(for: key) == "hunter2")
        #expect(await store.hasValue(for: key))

        try await store.reset(key)
        #expect(try await store.value(for: key) == "")
        #expect(await store.hasValue(for: key) == false)
    }

    @Test func hasValueIgnoresNonEmptyDefault() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let keyWithDefault = SecretFileKey(
            id: "x.withDefault",
            fileName: "x-with-default",
            defaultValue: "fallback"
        )
        let store = SecretFileStore(baseDirectory: dir)
        // No file written: value() returns the default, but the secret is absent.
        #expect(try await store.value(for: keyWithDefault) == "fallback")
        #expect(await store.hasValue(for: keyWithDefault) == false)

        try await store.set("real", for: keyWithDefault)
        #expect(await store.hasValue(for: keyWithDefault))
    }

    @Test func writesOwnerOnlyPermissions() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SecretFileStore(baseDirectory: dir)
        try await store.set("secret", for: key)

        let attrs = try FileManager.default.attributesOfItem(atPath: store.fileURL(for: key).path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(perms == 0o600)
    }

    @Test func emptyValueClears() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SecretFileStore(baseDirectory: dir)
        try await store.set("secret", for: key)
        try await store.set("\n", for: key)
        #expect(try await store.value(for: key) == "")
    }

    @Test func trimsTrailingNewline() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SecretFileStore(baseDirectory: dir)
        try await store.set("secret\n", for: key)
        #expect(try await store.value(for: key) == "secret")
    }

    @Test func valuesStreamYieldsCurrentThenChange() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SecretFileStore(baseDirectory: dir)
        try await store.set("first", for: key)

        var iterator = store.values(for: key).makeAsyncIterator()
        let initial = await iterator.next()
        #expect(initial == "first")

        try await store.set("second", for: key)
        let updated = await iterator.next()
        #expect(updated == "second")
    }

    @Test func rejectsOversizedSecretBeforeStringConversion() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(key.fileName)
        try Data(repeating: 0x78, count: SecretFileStore.maximumSecretUTF8Bytes + 1)
            .write(to: url)

        let store = SecretFileStore(baseDirectory: dir)
        var threw = false
        do {
            _ = try await store.value(for: key)
        } catch {
            threw = true
        }
        #expect(threw)
    }

    @Test func rejectsFIFOWithoutBlocking() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(key.fileName)
        #expect(url.path.withCString { Darwin.mkfifo($0, mode_t(S_IRUSR | S_IWUSR)) } == 0)

        let store = SecretFileStore(baseDirectory: dir)
        var threw = false
        do {
            _ = try await store.value(for: key)
        } catch {
            threw = true
        }
        #expect(threw)
    }

    @Test func atomicWriteReplacesSymlinkWithoutTouchingTarget() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let target = dir.appendingPathComponent("target")
        let url = dir.appendingPathComponent(key.fileName)
        try Data("target-secret".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)

        let store = SecretFileStore(baseDirectory: dir)
        try await store.set("new-secret", for: key)

        #expect(try String(contentsOf: target, encoding: .utf8) == "target-secret")
        #expect(try await store.value(for: key) == "new-secret")
        var metadata = stat()
        #expect(lstat(url.path, &metadata) == 0)
        #expect((metadata.st_mode & S_IFMT) == S_IFREG)
    }

    @Test func rejectsAncestorSymlinkWithoutWritingThroughIt() async throws {
        let root = tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let real = root.appendingPathComponent("real", isDirectory: true)
        let link = root.appendingPathComponent("link", isDirectory: true)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)

        let store = SecretFileStore(
            baseDirectory: link.appendingPathComponent("secrets", isDirectory: true)
        )
        var threw = false
        do {
            try await store.set("must-not-escape", for: key)
        } catch {
            threw = true
        }
        #expect(threw)
        #expect(!FileManager.default.fileExists(
            atPath: real.appendingPathComponent("secrets", isDirectory: true).path
        ))
    }

    @Test func resetUnlinksSymlinkWithoutTouchingTarget() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let target = dir.appendingPathComponent("target")
        let url = dir.appendingPathComponent(key.fileName)
        try Data("target-secret".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)

        let store = SecretFileStore(baseDirectory: dir)
        try await store.reset(key)

        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(try String(contentsOf: target, encoding: .utf8) == "target-secret")
    }

    @Test func refusesInsecureSecretFile() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SecretFileStore(baseDirectory: dir)
        try await store.set("secret", for: key)
        let url = store.fileURL(for: key)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)

        var threw = false
        do {
            _ = try await store.value(for: key)
        } catch {
            threw = true
        }
        #expect(threw)
        #expect(await store.hasValue(for: key) == false)
    }
}
