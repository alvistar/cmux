public import Foundation
import Darwin

/// Typed read/write/observe access to secret strings, each stored in its own
/// `0600` file under a base directory.
///
/// The store is an `actor`; reads, writes, and reset are `async`. It is the
/// secret-handling sibling of ``JSONConfigStore`` and
/// ``UserDefaultsSettingsStore``, and only accepts ``SecretFileKey``. Unlike
/// ``JSONConfigStore`` it never serializes the value into the shared
/// `cmux.json`: each secret is written to its own file with owner-only
/// permissions, so the secret never appears in a config users edit, copy,
/// version, or template.
///
/// Files resolve to `<baseDirectory>/<key.fileName>`. The app constructs the
/// store with `~/.config/cmux` (the same directory as `cmux.json`); tests pass
/// a temporary directory.
///
/// ```swift
/// let store = SecretFileStore(baseDirectory: configDirectory)
/// try await store.set("hunter2", for: catalog.automation.socketPassword)
/// for await secret in store.values(for: catalog.automation.socketPassword) {
///     // react to the secret changing
/// }
/// ```
public actor SecretFileStore {
    /// Secret files are small authentication values, not bulk storage. The
    /// bound applies before UTF-8 conversion and while reading from disk.
    public static let maximumSecretUTF8Bytes = 64 * 1024

    private static let maximumPathBytes = 4 * 1024
    private static let readChunkBytes = 4 * 1024
    /// Posted (in process) after any secret file is written or cleared.
    ///
    /// `userInfo[SecretFileStore.changedKeyIDKey]` carries the affected key's
    /// ``SecretFileKey/id``. ``values(for:)`` listens for this and re-reads.
    public static let didChangeNotification = Notification.Name("cmux.secretFileStoreDidChange")

    /// `userInfo` key under which ``didChangeNotification`` carries the changed key id.
    public static let changedKeyIDKey = "keyID"

    /// The directory secret files are resolved under.
    public nonisolated let baseDirectory: URL

    /// Creates a store rooted at `baseDirectory`.
    /// - Parameter baseDirectory: The directory holding the secret files
    ///   (created on first write if absent). The app uses `~/.config/cmux`.
    public init(baseDirectory: URL) {
        self.baseDirectory = baseDirectory
    }

    /// The current secret for `key`, or its ``SecretFileKey/defaultValue`` when absent/empty.
    /// - Throws: If the file exists but cannot be read.
    public func value(for key: SecretFileKey) throws -> String {
        guard let data = try readSecretData(for: key) else {
            return key.defaultValue
        }
        guard let raw = String(data: data, encoding: .utf8) else {
            return key.defaultValue
        }
        let normalized = Self.normalized(raw)
        return normalized ?? key.defaultValue
    }

    /// Whether a non-empty secret is stored on disk for `key`.
    ///
    /// This inspects the stored file directly and ignores
    /// ``SecretFileKey/defaultValue``, so a key with a non-empty default does not
    /// make an absent secret look present.
    public func hasValue(for key: SecretFileKey) -> Bool {
        guard let data = try? readSecretData(for: key),
              let raw = String(data: data, encoding: .utf8) else {
            return false
        }
        return Self.normalized(raw) != nil
    }

    /// Writes `value` to the key's `0600` file, or clears it when empty after
    /// newline-trimming, then posts ``didChangeNotification``.
    /// - Throws: If the directory cannot be created or the write fails.
    public func set(_ value: String, for key: SecretFileKey) throws {
        let normalized = value.trimmingCharacters(in: .newlines)
        if normalized.isEmpty {
            try reset(key)
            return
        }
        guard normalized.utf8.count <= Self.maximumSecretUTF8Bytes else {
            throw SecretFileStoreError.secretTooLong
        }
        let directoryDescriptor = try openSecretDirectory(createIfMissing: true)
        defer { Darwin.close(directoryDescriptor) }
        let url = secureFileURL(for: key)
        try writeSecretData(Data(normalized.utf8), to: url, directoryDescriptor: directoryDescriptor)
        postChange(for: key)
    }

    /// Deletes the key's secret file (if present), then posts ``didChangeNotification``.
    /// - Throws: If the file exists but cannot be removed.
    public func reset(_ key: SecretFileKey) throws {
        let url = secureFileURL(for: key)
        guard Self.isSafeSecretFileURL(url) else {
            throw SecretFileStoreError.unsafePath
        }
        guard let directoryDescriptor = try openExistingSecretDirectory() else { return }
        defer { Darwin.close(directoryDescriptor) }
        let name = url.lastPathComponent
        var metadata = stat()
        let found = name.withCString {
            Darwin.fstatat(directoryDescriptor, $0, &metadata, AT_SYMLINK_NOFOLLOW)
        }
        guard found == 0 else {
            if errno == ENOENT { return }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let fileType = metadata.st_mode & S_IFMT
        guard fileType != S_IFDIR else {
            throw SecretFileStoreError.notRegularFile
        }
        if fileType == S_IFREG {
            guard metadata.st_uid == getuid(), metadata.st_nlink == 1 else {
                throw SecretFileStoreError.insecureFile
            }
        } else if fileType != S_IFLNK {
            // Do not remove device nodes, sockets, or other special entries
            // that may have been planted at the key path.
            throw SecretFileStoreError.notRegularFile
        }
        guard name.withCString({ Darwin.unlinkat(directoryDescriptor, $0, 0) }) == 0 else {
            if errno == ENOENT { return }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        postChange(for: key)
    }

    /// An `AsyncStream` yielding the current secret and every later change.
    ///
    /// The first element is the current value; subsequent elements arrive when
    /// ``didChangeNotification`` fires for this key. Buffering is
    /// `.bufferingNewest(1)`. Cancelling the consuming `Task` removes the
    /// observer token, cancels the bounded drain task, and ends the stream.
    public nonisolated func values(for key: SecretFileKey) -> AsyncStream<String> {
        AsyncStream<String>(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let (signals, signalContinuation) = AsyncStream<Void>.makeStream(
                bufferingPolicy: .bufferingNewest(1)
            )

            let observer = NotificationObserverToken(
                NotificationCenter.default.addObserver(
                    forName: SecretFileStore.didChangeNotification,
                    object: nil,
                    queue: nil
                ) { [weak self] note in
                    if let changedID = note.userInfo?[SecretFileStore.changedKeyIDKey] as? String,
                       changedID != key.id {
                        return
                    }
                    guard self != nil else { return }
                    signalContinuation.yield(())
                }
            )

            let drainTask = Task { [weak self] in
                guard let self else {
                    continuation.finish()
                    return
                }
                var lastYielded = (try? await self.value(for: key)) ?? key.defaultValue
                continuation.yield(lastYielded)

                for await _ in signals {
                    if Task.isCancelled { break }
                    let current = (try? await self.value(for: key)) ?? key.defaultValue
                    if current != lastYielded {
                        lastYielded = current
                        continuation.yield(current)
                    }
                }
                continuation.finish()
            }

            continuation.onTermination = { _ in
                drainTask.cancel()
                signalContinuation.finish()
                observer.remove()
            }
        }
    }

    /// The on-disk URL backing `key`.
    public nonisolated func fileURL(for key: SecretFileKey) -> URL {
        baseDirectory.appendingPathComponent(key.fileName, isDirectory: false)
    }

    /// Returns the same key path after resolving only the two root-owned
    /// Darwin aliases used by normal temporary directories. Other symlinks are
    /// rejected by the descriptor walk below instead of being trusted.
    private func secureFileURL(for key: SecretFileKey) -> URL {
        let canonicalBase = Self.canonicalBaseDirectoryURL(baseDirectory)
        return canonicalBase.appendingPathComponent(key.fileName, isDirectory: false)
    }

    // MARK: - Secure file operations

    /// Opens the configured directory without following its final symlink.
    /// On a write, missing directories are created with owner-only mode and an
    /// existing directory owned by this user is repaired to `0700`. Keeping the
    /// descriptor open makes the subsequent temp-file and rename operations
    /// independent of path swaps.
    private func openSecretDirectory(createIfMissing: Bool) throws -> Int32 {
        guard Self.isSafeBaseDirectoryURL(baseDirectory) else {
            throw SecretFileStoreError.unsafePath
        }

        // Walk from the root with `openat`, so a symlink in any ancestor cannot
        // redirect a secret outside the configured trust root. `FileManager`
        // and a single path-based `open` would follow such a symlink.
        let canonicalBase = Self.canonicalBaseDirectoryURL(baseDirectory)
        let components = canonicalBase.pathComponents.dropFirst()
        guard !components.isEmpty else {
            throw SecretFileStoreError.insecureDirectory
        }
        var descriptor = Darwin.open(
            "/",
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK
        )
        guard descriptor >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        for (offset, component) in components.enumerated() {
            let isFinal = offset == components.count - 1
            var child = component.withCString {
                Darwin.openat(
                    descriptor,
                    $0,
                    O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK
                )
            }
            if child < 0, errno == ENOENT, createIfMissing {
                let made = component.withCString {
                    Darwin.mkdirat(descriptor, $0, mode_t(S_IRWXU))
                }
                if made != 0, errno != EEXIST {
                    let code = POSIXErrorCode(rawValue: errno) ?? .EIO
                    Darwin.close(descriptor)
                    throw POSIXError(code)
                }
                child = component.withCString {
                    Darwin.openat(
                        descriptor,
                        $0,
                        O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK
                    )
                }
            }
            guard child >= 0 else {
                let code = POSIXErrorCode(rawValue: errno) ?? .EIO
                Darwin.close(descriptor)
                throw POSIXError(code)
            }

            var metadata = stat()
            guard Darwin.fstat(child, &metadata) == 0,
                  (metadata.st_mode & S_IFMT) == S_IFDIR else {
                let code = POSIXErrorCode(rawValue: errno) ?? .ENOTDIR
                Darwin.close(child)
                Darwin.close(descriptor)
                throw POSIXError(code)
            }

            // Non-final ancestors may be system-owned, but they must not be
            // writable by another user. The final directory is always owned by
            // this user and is repaired to owner-only mode before use.
            if isFinal {
                guard metadata.st_uid == getuid() else {
                    Darwin.close(child)
                    Darwin.close(descriptor)
                    throw SecretFileStoreError.insecureDirectory
                }
                if metadata.st_mode & mode_t(S_IRWXG | S_IRWXO) != 0 {
                    guard Darwin.fchmod(child, mode_t(S_IRWXU)) == 0 else {
                        let code = POSIXErrorCode(rawValue: errno) ?? .EIO
                        Darwin.close(child)
                        Darwin.close(descriptor)
                        throw POSIXError(code)
                    }
                }
            } else if metadata.st_mode & mode_t(S_IWGRP | S_IWOTH) != 0 {
                Darwin.close(child)
                Darwin.close(descriptor)
                throw SecretFileStoreError.insecureDirectory
            }

            Darwin.close(descriptor)
            descriptor = child
        }
        return descriptor
    }

    /// Reads a secret through bounded, descriptor-relative IO. This avoids
    /// both unbounded `Data(contentsOf:)` allocation and ancestor symlink
    /// swaps while a local process races the read.
    private func readSecretData(for key: SecretFileKey) throws -> Data? {
        let url = secureFileURL(for: key)
        guard Self.isSafeSecretFileURL(url) else {
            throw SecretFileStoreError.unsafePath
        }
        guard let directoryDescriptor = try openExistingSecretDirectory() else {
            return nil
        }
        defer { Darwin.close(directoryDescriptor) }
        let name = url.lastPathComponent
        let descriptor = name.withCString {
            Darwin.openat(
                directoryDescriptor,
                $0,
                O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK
            )
        }
        guard descriptor >= 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { Darwin.close(descriptor) }

        var initial = stat()
        guard Darwin.fstat(descriptor, &initial) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard (initial.st_mode & S_IFMT) == S_IFREG,
              initial.st_uid == getuid(),
              initial.st_nlink == 1,
              initial.st_size >= 0 else {
            throw SecretFileStoreError.notRegularFile
        }
        let initialSize = UInt64(initial.st_size)
        guard initialSize <= UInt64(Self.maximumSecretUTF8Bytes) else {
            throw SecretFileStoreError.secretTooLong
        }
        let mode = initial.st_mode & mode_t(S_IRWXU | S_IRWXG | S_IRWXO)
        guard mode & mode_t(S_IRWXG | S_IRWXO) == 0,
              mode & mode_t(S_IRUSR) != 0 else {
            throw SecretFileStoreError.insecureFile
        }

        var data = Data()
        data.reserveCapacity(Int(initialSize))
        var buffer = [UInt8](repeating: 0, count: Self.readChunkBytes)
        while true {
            let count = buffer.withUnsafeMutableBytes { raw in
                Darwin.read(descriptor, raw.baseAddress, raw.count)
            }
            if count > 0 {
                guard data.count <= Self.maximumSecretUTF8Bytes - count else {
                    throw SecretFileStoreError.secretTooLong
                }
                data.append(contentsOf: buffer[0..<count])
            } else if count == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }

        var final = stat()
        guard Darwin.fstat(descriptor, &final) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard final.st_size == initial.st_size,
              final.st_uid == initial.st_uid,
              final.st_nlink == initial.st_nlink,
              final.st_ino == initial.st_ino,
              (final.st_mode & S_IFMT) == S_IFREG,
              final.st_mode & mode_t(S_IRWXG | S_IRWXO) == 0,
              data.count <= Self.maximumSecretUTF8Bytes else {
            throw SecretFileStoreError.secretChangedDuringRead
        }
        return data
    }

    /// Opens the configured directory when it exists. Missing directories are
    /// normal for a read or reset, while every other trust failure is reported
    /// to the caller instead of being silently treated as an absent secret.
    private func openExistingSecretDirectory() throws -> Int32? {
        do {
            return try openSecretDirectory(createIfMissing: false)
        } catch let error as POSIXError where error.code == .ENOENT {
            return nil
        }
    }

    /// Publishes a secret using an owner-only temp file and `renameat` relative
    /// to an already-open directory descriptor. The destination entry is
    /// replaced atomically and a destination symlink is never followed.
    private func writeSecretData(
        _ data: Data,
        to url: URL,
        directoryDescriptor: Int32
    ) throws {
        guard data.count <= Self.maximumSecretUTF8Bytes,
              Self.isSafeSecretFileURL(url) else {
            throw SecretFileStoreError.unsafePath
        }
        let destinationName = url.lastPathComponent
        var temporaryName = "." + destinationName + "." + UUID().uuidString.lowercased() + ".tmp"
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
            temporaryName = "." + destinationName + "." + UUID().uuidString.lowercased() + ".tmp"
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
        guard wrote else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard Darwin.fsync(temporaryDescriptor) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard temporaryName.withCString({ temporary in
            destinationName.withCString { destination in
                Darwin.renameat(directoryDescriptor, temporary, directoryDescriptor, destination) == 0
            }
        }) else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        published = true
        guard Darwin.fsync(directoryDescriptor) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private static func isSafeBaseDirectoryURL(_ url: URL) -> Bool {
        guard url.isFileURL,
              url.path.hasPrefix("/"),
              url.path.utf8.count <= maximumPathBytes,
              !url.path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            return false
        }
        // Reject lexical traversal instead of relying on URL standardization.
        // The base directory is a caller-supplied trust root; accepting `..`
        // here would make a valid key write outside that root.
        guard !url.pathComponents.contains(".") && !url.pathComponents.contains("..") else {
            return false
        }
        let canonical = canonicalBaseDirectoryURL(url)
        return canonical.path.utf8.count <= maximumPathBytes
    }

    private static func canonicalBaseDirectoryURL(_ url: URL) -> URL {
        let path = url.path
        for (alias, target) in [("/var", "/private/var"), ("/tmp", "/private/tmp")] {
            if path == alias {
                return URL(fileURLWithPath: target, isDirectory: true)
            }
            if path.hasPrefix(alias + "/") {
                return URL(fileURLWithPath: target + path.dropFirst(alias.count), isDirectory: true)
            }
        }
        return url
    }

    private static func isSafeSecretFileURL(_ url: URL) -> Bool {
        guard isSafeBaseDirectoryURL(url),
              let name = url.pathComponents.last,
              !name.isEmpty,
              name != ".",
              name != "..",
              name.utf8.count <= 255,
              !name.contains("/"),
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            return false
        }
        return true
    }

    private func postChange(for key: SecretFileKey) {
        NotificationCenter.default.post(
            name: Self.didChangeNotification,
            object: nil,
            userInfo: [Self.changedKeyIDKey: key.id]
        )
    }

    private static func normalized(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .newlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

private enum SecretFileStoreError: Error, Equatable {
    case unsafePath
    case insecureDirectory
    case insecureFile
    case notRegularFile
    case secretTooLong
    case secretChangedDuringRead
}
