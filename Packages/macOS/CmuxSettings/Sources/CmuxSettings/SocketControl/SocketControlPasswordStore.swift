public import Foundation
import Darwin
#if canImport(Security)
import Security
#endif

/// Reads, writes, and verifies the local control-socket password.
///
/// Constructed at the app's startup site and injected where socket auth is performed
/// (rather than reached through a global). All collaborators (environment, the password
/// file URL, and the legacy keychain load/delete operations) are injected, so the store
/// is fully testable against a temp file and a fake keychain.
///
/// The password sources, highest priority first, are the `CMUX_SOCKET_PASSWORD`
/// environment variable, the password file, and (only when `allowLazyKeychainFallback`
/// is set) the legacy keychain entry.
public struct SocketControlPasswordStore: Sendable {
    /// Posted after the password file is written or cleared, so observers can re-read it.
    public static let didChangeNotification = Notification.Name("cmux.socketControlPasswordDidChange")

    /// Default password file name.
    public static let fileName = "socket-control-password"

    /// Passwords are authentication material, not bulk data. This bound also
    /// limits allocations when a state file, environment, or legacy keychain
    /// item has been tampered with.
    public static let maximumPasswordUTF8Bytes = 64 * 1024

    private static let keychainMigrationDefaultsKey = "socketControlPasswordMigrationVersion"
    private static let keychainMigrationVersion = 1
    private static let legacyKeychainService = "com.cmuxterm.app.socket-control"
    private static let legacyKeychainAccount = "local-socket-password"

    private let environment: [String: String]
    private let fileURLOverride: URL?
    private let loadKeychainPassword: @Sendable () -> String?
    private let deleteKeychainPassword: @Sendable () -> Bool
    // FileManager is Apple-documented thread-safe for the file operations used here
    // (existence checks, directory creation, attribute writes, removal), so it is safe
    // to read from the synchronous, `nonisolated` socket-auth path without isolation.
    private nonisolated(unsafe) let fileManager: FileManager

    /// Creates a password store backed by the real legacy keychain.
    /// - Parameters:
    ///   - environment: The process environment used to read `CMUX_SOCKET_PASSWORD`.
    ///   - fileURL: An explicit password file URL; defaults to the Application Support location.
    ///   - fileManager: The file manager used to read and write the password file; defaults to `.default`.
    public init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileURL: URL? = nil,
        fileManager: FileManager = .default
    ) {
        // An init body (unlike a default-argument value) may reference private statics,
        // so the real keychain accessors stay private to the type.
        self.init(
            environment: environment,
            fileURL: fileURL,
            fileManager: fileManager,
            loadKeychainPassword: { Self.loadLegacyPasswordFromKeychain() },
            deleteKeychainPassword: { Self.deleteLegacyPasswordFromKeychain() }
        )
    }

    /// Creates a password store with explicit keychain accessors, for testing.
    /// - Parameters:
    ///   - environment: The process environment used to read `CMUX_SOCKET_PASSWORD`.
    ///   - fileURL: An explicit password file URL; defaults to the Application Support location.
    ///   - fileManager: The file manager used to read and write the password file; defaults to `.default`.
    ///   - loadKeychainPassword: Reads the legacy keychain password.
    ///   - deleteKeychainPassword: Deletes the legacy keychain entry.
    public init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileURL: URL? = nil,
        fileManager: FileManager = .default,
        loadKeychainPassword: @escaping @Sendable () -> String?,
        deleteKeychainPassword: @escaping @Sendable () -> Bool
    ) {
        self.environment = environment
        self.fileURLOverride = fileURL
        self.fileManager = fileManager
        self.loadKeychainPassword = loadKeychainPassword
        self.deleteKeychainPassword = deleteKeychainPassword
    }

    /// The configured password from the highest-priority available source, if any.
    /// - Parameter allowLazyKeychainFallback: Whether to consult the legacy keychain as a last resort.
    /// - Returns: The configured password, or `nil` when none is set.
    public func configuredPassword(allowLazyKeychainFallback: Bool = false) -> String? {
        if let envPassword = Self.normalized(environment[SocketControlSettings.socketPasswordEnvKey]) {
            return envPassword
        }
        if let filePassword = (try? loadPassword()) ?? nil {
            return filePassword
        }
        guard allowLazyKeychainFallback else {
            return nil
        }
        // The legacy keychain is the lowest-priority source and is only consulted
        // when neither the environment nor the file holds a password. In steady
        // state the file holds it (the keychain entry is migrated then deleted),
        // so this read is rare; reading on demand keeps the store free of shared
        // mutable state (no lock, trivially `Sendable`).
        return Self.normalized(loadKeychainPassword())
    }

    /// Whether a non-empty password is configured.
    /// - Parameter allowLazyKeychainFallback: Whether to consult the legacy keychain as a last resort.
    public func hasConfiguredPassword(allowLazyKeychainFallback: Bool = false) -> Bool {
        guard let configured = configuredPassword(allowLazyKeychainFallback: allowLazyKeychainFallback) else {
            return false
        }
        return !configured.isEmpty
    }

    /// Whether `candidate` matches the configured password.
    /// - Parameters:
    ///   - candidate: The password to check.
    ///   - allowLazyKeychainFallback: Whether to consult the legacy keychain as a last resort.
    /// - Returns: `true` only when a non-empty password is configured and equals `candidate`.
    public func verify(password candidate: String, allowLazyKeychainFallback: Bool = false) -> Bool {
        guard candidate.utf8.count <= Self.maximumPasswordUTF8Bytes else {
            return false
        }
        guard let expected = configuredPassword(allowLazyKeychainFallback: allowLazyKeychainFallback),
              !expected.isEmpty else {
            return false
        }
        return Self.constantTimeEquals(expected, candidate)
    }

    /// Compares two strings in time independent of where they first differ.
    ///
    /// The socket is local-only, so the timing-attack surface is small, but this
    /// is an auth path: a length-and-content comparison that always scans the
    /// full expected password removes any ambiguity about early-exit leakage.
    private static func constantTimeEquals(_ expected: String, _ candidate: String) -> Bool {
        let expectedBytes = Array(expected.utf8)
        let candidateBytes = Array(candidate.utf8)
        var difference = expectedBytes.count ^ candidateBytes.count
        for index in expectedBytes.indices {
            // Fold every expected byte in; index into candidate safely so a
            // length mismatch never short-circuits the scan.
            let candidateByte = index < candidateBytes.count ? candidateBytes[index] : 0
            difference |= Int(expectedBytes[index] ^ candidateByte)
        }
        return difference == 0
    }

    /// Migrates a legacy keychain password into the password file once, then deletes the keychain entry.
    /// - Parameter defaults: The defaults used to record that migration has run.
    public func migrateLegacyKeychainPasswordIfNeeded(defaults: UserDefaults = .standard) {
        guard defaults.integer(forKey: Self.keychainMigrationDefaultsKey) < Self.keychainMigrationVersion else {
            return
        }

        guard let legacyPassword = Self.normalized(loadKeychainPassword()) else {
            defaults.set(Self.keychainMigrationVersion, forKey: Self.keychainMigrationDefaultsKey)
            return
        }

        do {
            if try loadPassword() == nil {
                try savePassword(legacyPassword)
            }
            guard deleteKeychainPassword() else {
                return
            }
            defaults.set(Self.keychainMigrationVersion, forKey: Self.keychainMigrationDefaultsKey)
        } catch {
            // Leave migration unset so it retries on next launch.
        }
    }

    /// The password stored in the password file, if present.
    /// - Returns: The trimmed password, or `nil` when the file is absent or empty.
    /// - Throws: If the file exists but cannot be read.
    public func loadPassword() throws -> String? {
        guard let fileURL = resolvedFileURL() else {
            return nil
        }
        guard let data = try readPasswordData(at: fileURL) else { return nil }
        guard let password = String(data: data, encoding: .utf8) else {
            return nil
        }
        return Self.normalized(password)
    }

    /// The authoritative password-file URL watched for out-of-process changes.
    public var passwordFileURL: URL? {
        resolvedFileURL()
    }

    /// Writes the password to the password file (or clears it when empty), then posts ``didChangeNotification``.
    /// - Parameter password: The password to store; an empty/whitespace value clears it.
    /// - Throws: If the file path cannot be resolved or the write fails.
    public func savePassword(_ password: String) throws {
        let normalized = password.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalized.isEmpty {
            try clearPassword()
            return
        }
        guard normalized.utf8.count <= Self.maximumPasswordUTF8Bytes else {
            throw SocketControlPasswordStoreError.passwordTooLong
        }

        guard let fileURL = resolvedFileURL() else {
            throw SocketControlPasswordStoreError.unresolvedPasswordFilePath
        }
        guard Self.isSafePasswordFileURL(fileURL) else {
            throw SocketControlPasswordStoreError.unresolvedPasswordFilePath
        }
        let directory = fileURL.deletingLastPathComponent()
        try Self.preparePasswordDirectory(at: directory, fileManager: fileManager)
        let data = Data(normalized.utf8)
        try writePasswordData(data, to: fileURL)
        NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
    }

    /// Deletes the password file (if present), then posts ``didChangeNotification``.
    /// - Throws: If the file exists but cannot be removed.
    public func clearPassword() throws {
        guard let fileURL = resolvedFileURL() else {
            return
        }
        guard Self.isSafePasswordFileURL(fileURL) else {
            return
        }
        // `FileManager.removeItem(at:)` follows a path and recursively removes
        // a directory. A local attacker who swaps the password path after an
        // existence check could therefore turn "clear" into a directory
        // deletion. `unlink(2)` removes only the final directory entry and
        // never follows a symlink or descends into a directory.
        guard try Self.unlinkPasswordPath(at: fileURL) else { return }
        NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
    }

    /// The default password file URL within the cmux state directory.
    ///
    /// Resolves to `<directory>/socket-control-password`, where `directory`
    /// defaults to ``CmuxStateDirectory`` (`~/.local/state/cmux`). The file lives
    /// outside Application Support so the separately-signed `cmux` CLI can read it
    /// on the agent hook path without triggering the macOS Sequoia "access data
    /// from other apps" prompt (https://github.com/manaflow-ai/cmux/issues/5146).
    ///
    /// The `fileManager` is injected (no ambient default) so the resolution has no
    /// hidden global state; composition roots pass `.default`.
    /// - Parameters:
    ///   - directory: An explicit directory to hold the file; when `nil`, the
    ///     ``CmuxStateDirectory`` location is resolved via `fileManager`.
    ///   - fileManager: The file manager used to resolve the user's home.
    /// - Returns: The password file URL.
    public static func defaultPasswordFileURL(
        directory: URL? = nil,
        fileManager: FileManager
    ) -> URL? {
        let controlDirectory = directory
            ?? CmuxStateDirectory.url(homeDirectory: fileManager.homeDirectoryForCurrentUser)
        return controlDirectory.appendingPathComponent(fileName, isDirectory: false)
    }

    /// Moves a password file from `legacyURL` to `destination` when `destination`
    /// is absent, preserving owner-only permissions.
    ///
    /// Used to relocate the socket password out of the legacy Application Support
    /// location (see ``defaultPasswordFileURL(directory:fileManager:)``). Falls
    /// back to a copy when an atomic move is not possible (e.g. a cross-device
    /// move), so a configured password is never lost; on the copy path the legacy
    /// file is then removed so no stale credential copy is left behind in the
    /// TCC-protected directory.
    ///
    /// The `fileManager` is injected (no ambient default) so the migration is
    /// deterministic in tests.
    /// - Parameters:
    ///   - legacyURL: The existing password file to relocate.
    ///   - destination: The new password file path.
    ///   - fileManager: The file manager used for the filesystem operations.
    /// - Returns: `true` when a file was relocated, `false` when nothing was done
    ///   (no legacy file, destination already present, or same path).
    @discardableResult
    public static func migratePasswordFile(
        from legacyURL: URL,
        to destination: URL,
        fileManager: FileManager
    ) -> Bool {
        guard isSafePasswordFileURL(legacyURL),
              isSafePasswordFileURL(destination),
              isRegularPasswordFile(at: legacyURL),
              isAbsentPasswordPath(at: destination),
              legacyURL.standardizedFileURL != destination.standardizedFileURL else {
            return false
        }
        do {
            try preparePasswordDirectory(
                at: destination.deletingLastPathComponent(),
                fileManager: fileManager
            )
            try fileManager.moveItem(at: legacyURL, to: destination)
        } catch {
            guard (try? fileManager.copyItem(at: legacyURL, to: destination)) != nil else {
                return false
            }
            // The move failed but the copy succeeded; remove the legacy original
            // so a stale password copy is not left in the TCC-protected directory.
            // Remove only the final directory entry. `removeItem(at:)` follows
            // path components and can recursively delete a directory if the
            // legacy path is swapped after the copy check.
            _ = try? unlinkPasswordPath(at: legacyURL)
        }
        guard isRegularPasswordFile(at: destination) else { return false }
        // The destination may have been replaced by a symlink between the
        // copy/move and this point. Refuse to report success in that case and
        // do not let a later reader follow the replacement. Also fail closed
        // when the permission repair did not succeed. Ignoring that error
        // would leave a migrated credential readable by other local users.
        guard (try? fileManager.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: destination.path
        )) != nil else {
            return false
        }
        return isOwnerOnlyPasswordFile(at: destination)
    }

    /// Migrates the socket password out of the legacy Application Support location
    /// (`~/Library/Application Support/cmux/socket-control-password`) into the
    /// current ``CmuxStateDirectory`` location, once.
    ///
    /// The app — which owns its Application Support data and can read it without a
    /// TCC prompt — calls this on launch so an existing user's configured socket
    /// password survives the move to the non-protected directory. Nothing on the
    /// CLI hook path reads the legacy location. The `fileManager` is injected (no
    /// ambient default); composition roots pass `.default`.
    /// - Parameter fileManager: The file manager used for the move.
    public static func migrateLegacyApplicationSupportPasswordFileIfNeeded(
        fileManager: FileManager
    ) {
        guard let destination = defaultPasswordFileURL(fileManager: fileManager),
              let legacyDirectory = CmuxStateDirectory.legacyApplicationSupportURL(fileManager: fileManager) else {
            return
        }
        migratePasswordFile(
            from: legacyDirectory.appendingPathComponent(fileName, isDirectory: false),
            to: destination,
            fileManager: fileManager
        )
    }

    private func resolvedFileURL() -> URL? {
        fileURLOverride ?? Self.defaultPasswordFileURL(fileManager: fileManager)
    }

    /// Creates and verifies the directory that contains the password. The
    /// descriptor check prevents a final directory symlink and repairs an
    /// existing directory owned by this user to owner-only mode before a
    /// credential is published there.
    private static func preparePasswordDirectory(
        at url: URL,
        fileManager: FileManager
    ) throws {
        guard isSafePasswordDirectoryURL(url) else {
            throw SocketControlPasswordStoreError.unresolvedPasswordFilePath
        }
        try fileManager.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let canonicalURL = canonicalPasswordDirectoryURL(url)
        let descriptor = Darwin.open(
            canonicalURL.path,
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK
        )
        guard descriptor >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { Darwin.close(descriptor) }
        var metadata = stat()
        guard Darwin.fstat(descriptor, &metadata) == 0,
              (metadata.st_mode & S_IFMT) == S_IFDIR,
              metadata.st_uid == getuid() else {
            throw SocketControlPasswordStoreError.unresolvedPasswordFilePath
        }
        if metadata.st_mode & mode_t(S_IRWXG | S_IRWXO) != 0 {
            guard Darwin.fchmod(descriptor, mode_t(S_IRWXU)) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
    }

    /// Writes through a descriptor for the parent directory. Foundation's
    /// `.atomic` write does not guarantee the mode of its temporary file and
    /// can perform path-based operations after an attacker swaps a directory
    /// component. Keeping the directory descriptor open and publishing with
    /// `renameat` gives the credential a 0600 mode from creation and replaces
    /// a destination symlink instead of following it.
    private func writePasswordData(_ data: Data, to url: URL) throws {
        guard Self.isSafePasswordFileURL(url) else {
            throw SocketControlPasswordStoreError.unresolvedPasswordFilePath
        }
        let directoryURL = url.deletingLastPathComponent()
        let directoryDescriptor = Darwin.open(
            directoryURL.path,
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
        )
        guard directoryDescriptor >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { Darwin.close(directoryDescriptor) }

        var directoryMetadata = stat()
        guard Darwin.fstat(directoryDescriptor, &directoryMetadata) == 0,
              (directoryMetadata.st_mode & S_IFMT) == S_IFDIR,
              directoryMetadata.st_uid == getuid() else {
            throw SocketControlPasswordStoreError.unresolvedPasswordFilePath
        }
        if directoryMetadata.st_mode & mode_t(S_IRWXG | S_IRWXO) != 0 {
            guard Darwin.fchmod(directoryDescriptor, mode_t(S_IRWXU)) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }

        let destinationName = url.lastPathComponent
        var temporaryName = ".\(destinationName).\(UUID().uuidString.lowercased()).tmp"
        var temporaryDescriptor: Int32 = -1
        for _ in 0..<4 {
            temporaryDescriptor = temporaryName.withCString {
                Darwin.openat(
                    directoryDescriptor,
                    $0,
                    O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW,
                    mode_t(S_IRUSR | S_IWUSR)
                )
            }
            if temporaryDescriptor >= 0 { break }
            guard errno == EEXIST else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            temporaryName = ".\(destinationName).\(UUID().uuidString.lowercased()).tmp"
        }
        guard temporaryDescriptor >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: EEXIST) ?? .EIO)
        }

        var published = false
        defer {
            Darwin.close(temporaryDescriptor)
            if !published {
                temporaryName.withCString { _ = Darwin.unlinkat(directoryDescriptor, $0, 0) }
            }
        }
        guard Darwin.fchmod(temporaryDescriptor, mode_t(S_IRUSR | S_IWUSR)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        let wrote = data.withUnsafeBytes { bytes -> Bool in
            guard let baseAddress = bytes.baseAddress else { return true }
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(
                    temporaryDescriptor,
                    baseAddress.advanced(by: offset),
                    bytes.count - offset
                )
                if count > 0 {
                    offset += count
                } else if count < 0, errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
        guard wrote, Darwin.fsync(temporaryDescriptor) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        guard temporaryName.withCString({ temporary in
            destinationName.withCString { destination in
                Darwin.renameat(directoryDescriptor, temporary, directoryDescriptor, destination)
                    == 0
            }
        }) else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        published = true
        // Directory fsync makes the rename durable. A failure is reported,
        // because callers should not assume the credential survived a crash.
        guard Darwin.fsync(directoryDescriptor) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private static func isSafePasswordFileURL(_ url: URL) -> Bool {
        guard url.isFileURL,
              url.path.hasPrefix("/"),
              url.path.utf8.count <= 4 * 1024,
              !url.path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            return false
        }
        let name = url.lastPathComponent
        return !name.isEmpty
            && name != "."
            && name != ".."
            && name.utf8.count <= 255
            && !name.contains("/")
            && !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    }

    private static func isSafePasswordDirectoryURL(_ url: URL) -> Bool {
        guard url.isFileURL,
              url.path.hasPrefix("/"),
              url.path.utf8.count <= 4 * 1024,
              !url.path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            return false
        }
        return !url.pathComponents.contains(".") && !url.pathComponents.contains("..")
    }

    private static func canonicalPasswordDirectoryURL(_ url: URL) -> URL {
        let path = url.path
        for (alias, target) in [("/var", "/private/var"), ("/tmp", "/private/tmp")] {
            if path == alias {
                return URL(fileURLWithPath: target, isDirectory: true)
            }
            if path.hasPrefix(alias + "/") {
                return URL(
                    fileURLWithPath: target + String(path.dropFirst(alias.count)),
                    isDirectory: true
                )
            }
        }
        return url
    }

    private static func isRegularPasswordFile(at url: URL) -> Bool {
        var metadata = Darwin.stat()
        guard Darwin.lstat(url.path, &metadata) == 0 else { return false }
        return (metadata.st_mode & S_IFMT) == S_IFREG
            && metadata.st_uid == getuid()
            && metadata.st_nlink == 1
            && metadata.st_size >= 0
            && metadata.st_size <= off_t(maximumPasswordUTF8Bytes)
    }

    private static func isOwnerOnlyPasswordFile(at url: URL) -> Bool {
        var metadata = Darwin.stat()
        guard Darwin.lstat(url.path, &metadata) == 0 else { return false }
        let mode = metadata.st_mode & mode_t(S_IRWXU | S_IRWXG | S_IRWXO)
        return (metadata.st_mode & S_IFMT) == S_IFREG
            && metadata.st_uid == getuid()
            && metadata.st_nlink == 1
            && mode == mode_t(S_IRUSR | S_IWUSR)
            && metadata.st_size >= 0
            && metadata.st_size <= off_t(maximumPasswordUTF8Bytes)
    }

    private static func isAbsentPasswordPath(at url: URL) -> Bool {
        var metadata = Darwin.stat()
        guard Darwin.lstat(url.path, &metadata) != 0 else { return false }
        return errno == ENOENT
    }

    @discardableResult
    private static func unlinkPasswordPath(at url: URL) throws -> Bool {
        var metadata = stat()
        guard Darwin.lstat(url.path, &metadata) == 0 else {
            if errno == ENOENT { return false }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        // Refuse directories explicitly. `unlink` would fail for them too,
        // but the check gives callers a stable error instead of relying on
        // platform-specific errno wording.
        guard (metadata.st_mode & S_IFMT) != S_IFDIR else {
            throw POSIXError(.EISDIR)
        }
        guard Darwin.unlink(url.path) == 0 else {
            if errno == ENOENT { return false }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return true
    }

    private static func normalized(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.utf8.count <= Self.maximumPasswordUTF8Bytes else {
            return nil
        }
        return trimmed
    }

    /// Reads through a descriptor opened without following a symlink. The
    /// size is checked before allocation and again after reading to handle a
    /// writer racing an authorization attempt.
    private func readPasswordData(at url: URL) throws -> Data? {
        guard Self.isSafePasswordFileURL(url) else {
            throw SocketControlPasswordStoreError.unresolvedPasswordFilePath
        }
        // O_NONBLOCK prevents a hostile replacement with a FIFO or other
        // special file from blocking the socket-auth path before fstat can
        // reject the non-regular descriptor.
        let descriptor = Darwin.open(
            url.path,
            O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK
        )
        guard descriptor >= 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { close(descriptor) }

        var initial = stat()
        guard fstat(descriptor, &initial) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard (initial.st_mode & S_IFMT) == S_IFREG else { return nil }
        guard initial.st_uid == getuid(), initial.st_nlink == 1 else { return nil }
        let mode = initial.st_mode & mode_t(S_IRWXU | S_IRWXG | S_IRWXO)
        guard mode & mode_t(S_IRWXG | S_IRWXO) == 0,
              mode & mode_t(S_IRUSR) != 0 else { return nil }
        guard initial.st_size >= 0,
              UInt64(initial.st_size) <= UInt64(Self.maximumPasswordUTF8Bytes) else {
            throw SocketControlPasswordStoreError.passwordTooLong
        }

        var data = Data()
        data.reserveCapacity(Int(initial.st_size))
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = buffer.withUnsafeMutableBytes { rawBuffer in
                Darwin.read(descriptor, rawBuffer.baseAddress, rawBuffer.count)
            }
            if count > 0 {
                guard data.count <= Self.maximumPasswordUTF8Bytes - count else {
                    throw SocketControlPasswordStoreError.passwordTooLong
                }
                data.append(contentsOf: buffer[0..<count])
                continue
            }
            if count == 0 { break }
            if errno == EINTR { continue }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        var final = stat()
        guard fstat(descriptor, &final) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard final.st_size == initial.st_size,
              data.count <= Self.maximumPasswordUTF8Bytes else {
            throw SocketControlPasswordStoreError.passwordTooLong
        }
        return data
    }

    private static func loadLegacyPasswordFromKeychain() -> String? {
#if canImport(Security)
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: "com.cmuxterm.app.socket-control",
            kSecAttrAccount: "local-socket-password",
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne,
        ]

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            return nil
        }
        // Keychain data is normally tiny, but the item is an external
        // persistence boundary. Reject an oversized item before converting it
        // to a String or retaining it in the migration path.
        guard data.count <= maximumPasswordUTF8Bytes else {
            return nil
        }
        return String(data: data, encoding: .utf8)
#else
        return nil
#endif
    }

    private static func deleteLegacyPasswordFromKeychain() -> Bool {
#if canImport(Security)
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: "com.cmuxterm.app.socket-control",
            kSecAttrAccount: "local-socket-password",
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
#else
        return false
#endif
    }
}

/// An error thrown while persisting the control-socket password.
public enum SocketControlPasswordStoreError: Error, Equatable, Sendable {
    /// The password file path could not be resolved (Application Support was unavailable).
    case unresolvedPasswordFilePath
    /// The password exceeds the bounded authentication-material size.
    case passwordTooLong
}
