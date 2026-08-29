import Foundation
import Darwin
import Testing

@testable import CmuxSettings

@Suite(.serialized) struct SocketControlPasswordStoreTests {
    private func tempFileURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-pw-test-\(UUID().uuidString)")
            .appendingPathComponent("socket-control-password")
    }

    @Test func environmentPasswordTakesPriority() {
        let store = SocketControlPasswordStore(
            environment: ["CMUX_SOCKET_PASSWORD": "fromenv"],
            fileURL: tempFileURL()
        )
        #expect(store.configuredPassword() == "fromenv")
        #expect(store.hasConfiguredPassword())
        #expect(store.verify(password: "fromenv"))
        #expect(!store.verify(password: "wrong"))
    }

    @Test func saveLoadClearRoundTrip() throws {
        let url = tempFileURL()
        let store = SocketControlPasswordStore(environment: [:], fileURL: url)
        #expect(try store.loadPassword() == nil)
        #expect(!store.hasConfiguredPassword())

        // The store trims surrounding whitespace and newlines.
        try store.savePassword("  secret\n")
        #expect(try store.loadPassword() == "secret")
        #expect(store.verify(password: "secret"))

        try store.clearPassword()
        #expect(try store.loadPassword() == nil)
        #expect(!store.hasConfiguredPassword())
    }

    @Test func savingWhitespaceOnlyPasswordClears() throws {
        let url = tempFileURL()
        let store = SocketControlPasswordStore(environment: [:], fileURL: url)
        try store.savePassword("secret")
        #expect(try store.loadPassword() == "secret")
        // A value that is empty after whitespace/newline trimming clears the stored password.
        try store.savePassword("   \n\t")
        #expect(try store.loadPassword() == nil)
    }

    @Test func verifyRejectsWrongCandidate() throws {
        let store = SocketControlPasswordStore(environment: [:], fileURL: tempFileURL())
        try store.savePassword("hunter2")
        #expect(store.verify(password: "hunter2"))
        #expect(!store.verify(password: "hunter3"))
        // A length mismatch must not be accepted (constant-time comparison).
        #expect(!store.verify(password: "hunter"))
        #expect(!store.verify(password: "hunter22"))
    }

    @Test func rejectsOversizedPasswordMaterial() throws {
        let url = tempFileURL()
        let store = SocketControlPasswordStore(environment: [:], fileURL: url)
        let oversized = String(
            repeating: "x",
            count: SocketControlPasswordStore.maximumPasswordUTF8Bytes + 1
        )
        do {
            try store.savePassword(oversized)
            Issue.record("Oversized password was accepted")
        } catch let error as SocketControlPasswordStoreError {
            #expect(error == .passwordTooLong)
        }
        #expect(!store.verify(password: oversized))
    }

    @Test func atomicSaveReplacesSymlinkWithoutTouchingTarget() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-pw-symlink-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let target = directory.appendingPathComponent("target")
        let passwordURL = directory.appendingPathComponent(SocketControlPasswordStore.fileName)
        try Data("target-secret".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(
            at: passwordURL,
            withDestinationURL: target
        )

        let store = SocketControlPasswordStore(environment: [:], fileURL: passwordURL)
        try store.savePassword("new-secret")

        #expect(try store.loadPassword() == "new-secret")
        #expect(try String(contentsOf: target, encoding: .utf8) == "target-secret")
        var metadata = stat()
        #expect(lstat(passwordURL.path, &metadata) == 0)
        #expect((metadata.st_mode & S_IFMT) == S_IFREG)
    }

    @Test func clearPasswordDoesNotRemoveDirectoryAtPasswordPath() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-pw-clear-directory-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let passwordURL = directory.appendingPathComponent(SocketControlPasswordStore.fileName)
        let nested = passwordURL.appendingPathComponent("keep")
        try FileManager.default.createDirectory(at: passwordURL, withIntermediateDirectories: true)
        try Data("do not delete".utf8).write(to: nested)

        let store = SocketControlPasswordStore(environment: [:], fileURL: passwordURL)
        var didThrow = false
        do {
            try store.clearPassword()
        } catch {
            didThrow = true
        }
        #expect(didThrow)
        #expect(FileManager.default.fileExists(atPath: passwordURL.path))
        #expect(FileManager.default.fileExists(atPath: nested.path))
    }

    @Test func loadPasswordRejectsFIFOWithoutBlocking() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-pw-fifo-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fifo = directory.appendingPathComponent(SocketControlPasswordStore.fileName)
        let result = fifo.path.withCString { path in
            Darwin.mkfifo(path, mode_t(S_IRUSR | S_IWUSR))
        }
        #expect(result == 0)

        let store = SocketControlPasswordStore(environment: [:], fileURL: fifo)
        // A password path can be swapped by another local process. Opening
        // without O_NONBLOCK would wait forever for a FIFO writer before the
        // regular-file check runs.
        #expect(try store.loadPassword() == nil)
    }

    @Test func keychainFallbackOnlyConsultedWhenAllowed() {
        let counter = Counter()
        let store = SocketControlPasswordStore(
            environment: [:],
            fileURL: tempFileURL(),
            loadKeychainPassword: {
                counter.increment()
                return "fromkeychain"
            },
            deleteKeychainPassword: { true }
        )
        // Not consulted unless explicitly allowed.
        #expect(store.configuredPassword(allowLazyKeychainFallback: false) == nil)
        #expect(counter.value == 0)

        // Consulted only when allowed. The store holds no cache (it stays free of
        // shared mutable state), so each fallback-allowed read consults the keychain.
        #expect(store.configuredPassword(allowLazyKeychainFallback: true) == "fromkeychain")
        #expect(store.configuredPassword(allowLazyKeychainFallback: true) == "fromkeychain")
        #expect(counter.value == 2)
    }

    @Test func migrateMovesKeychainPasswordIntoFileOnce() throws {
        let url = tempFileURL()
        let deleted = Counter()
        let defaults = UserDefaults(suiteName: "cmux-pw-test-\(UUID().uuidString)")!
        let store = SocketControlPasswordStore(
            environment: [:],
            fileURL: url,
            loadKeychainPassword: { "legacy" },
            deleteKeychainPassword: {
                deleted.increment()
                return true
            }
        )

        store.migrateLegacyKeychainPasswordIfNeeded(defaults: defaults)
        #expect(try store.loadPassword() == "legacy")
        #expect(deleted.value == 1)

        // Second run is a no-op (migration version recorded).
        store.migrateLegacyKeychainPasswordIfNeeded(defaults: defaults)
        #expect(deleted.value == 1)
    }

    /// Reference-typed counter so the `@Sendable` keychain closures can record call counts.
    ///
    /// The keychain closures run inline and synchronously on the test thread while
    /// the store resolves a password; there is no concurrency, and the `.serialized`
    /// suite keeps it that way, so no synchronization primitive is needed.
    private final class Counter: @unchecked Sendable {
        // Mutated only from the single test thread (see the type doc comment).
        private nonisolated(unsafe) var count = 0
        var value: Int { count }
        func increment() { count += 1 }
    }
}
