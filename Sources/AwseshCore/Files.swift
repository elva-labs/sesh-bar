import Darwin
import Foundation

/// Filesystem primitives matching awsesh's: private atomic replacement,
/// refusal to follow symlinks to state files, and `flock` on sidecar files.
enum Files {
    static func ioError(_ path: String, _ code: Int32 = errno) -> AwseshStorageError {
        .io(path: path, code: code)
    }

    // MARK: - Types

    /// False when nothing is there; throws when it's something other than `type`.
    private static func verify(_ path: String, is type: mode_t) throws -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            let code = errno
            if code == ENOENT { return false }
            throw ioError(path, code)
        }
        guard info.st_mode & S_IFMT == type else { throw AwseshStorageError.unsafePath(path) }
        return true
    }

    @discardableResult
    static func verifyRegularFile(_ path: String) throws -> Bool { try verify(path, is: S_IFREG) }

    @discardableResult
    static func verifyDirectory(_ path: String) throws -> Bool { try verify(path, is: S_IFDIR) }

    static func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }

    // MARK: - Paths

    static func parent(_ path: String) -> String {
        (path as NSString).deletingLastPathComponent
    }

    static func name(_ path: String) -> String {
        (path as NSString).lastPathComponent
    }

    /// Nil when the path, or a link's target, doesn't exist.
    static func canonicalize(_ path: String) throws -> String? {
        guard let resolved = realpath(path, nil) else {
            let code = errno
            if code == ENOENT { return nil }
            throw ioError(path, code)
        }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// Canonicalize a directory even before its last components exist.
    static func resolveDirectory(_ path: String) throws -> String {
        if let resolved = try canonicalize(path) {
            try verifyDirectory(resolved)
            return resolved
        }
        let parent = parent(path)
        guard !exists(path), !parent.isEmpty, parent != path else {
            throw AwseshStorageError.unsafePath(path)
        }
        return join(try resolveDirectory(parent), name(path))
    }

    static func join(_ directory: String, _ name: String) -> String {
        directory.hasSuffix("/") ? directory + name : "\(directory)/\(name)"
    }

    static func contains(_ directory: String, _ path: String) -> Bool {
        path == directory || path.hasPrefix(join(directory, ""))
    }

    static func createDirectory(_ path: String) throws {
        if try verifyDirectory(path) { return }
        do {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            throw ioError(path, posixCode(error))
        }
        try verifyDirectory(path)
    }

    /// Entry names, or none when the directory doesn't exist.
    static func list(_ directory: String) throws -> [String] {
        guard exists(directory) else { return [] }
        do {
            return try FileManager.default.contentsOfDirectory(atPath: directory)
        } catch {
            throw ioError(directory, posixCode(error))
        }
    }

    private static func posixCode(_ error: Error) -> Int32 {
        let underlying = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError
        return underlying?.domain == NSPOSIXErrorDomain ? Int32(underlying!.code) : EIO
    }

    // MARK: - Contents

    static func readIfPresent(_ path: String) throws -> Data? {
        guard try verifyRegularFile(path) else { return nil }
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            let code = errno
            if code == ENOENT { return nil }
            throw ioError(path, code)
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            return try handle.readToEnd() ?? Data()
        } catch {
            throw ioError(path, posixCode(error))
        }
    }

    static func removeIfPresent(_ path: String) throws {
        guard unlink(path) != 0 else { return }
        let code = errno
        if code != ENOENT { throw ioError(path, code) }
    }

    /// Restore what `changes` replaced, newest first, and return the error to throw.
    static func rollback(_ changes: [FileChange], after operation: Error) -> Error {
        let failures = changes.reversed().compactMap { change -> String? in
            do { try change.restore(); return nil } catch { return error.localizedDescription }
        }
        return failures.isEmpty ? operation : AwseshStorageError.rollbackFailed(
            operation: operation.localizedDescription, failures: failures)
    }

    // MARK: - Locks

    /// Hold an exclusive lock on `path` while `body` runs.
    ///
    /// The sidecar file stays behind so that every process locks the same
    /// inode. `flock` belongs to the descriptor, so taking the same lock again
    /// inside `body` would wait for itself: never nest one. A process that
    /// hangs on to a lock must not freeze the menu bar, hence the timeout,
    /// which is short on the main thread. Locks are normally held for milliseconds.
    static func withLock<T>(_ path: String, timeout: TimeInterval = Thread.isMainThread ? 1 : 10,
                            _ body: () throws -> T) throws -> T {
        try verifyRegularFile(path)
        let descriptor = open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw ioError(path) }
        defer { close(descriptor) }
        let deadline = Date().addingTimeInterval(timeout)
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            guard code == EWOULDBLOCK || code == EINTR else { throw ioError(path, code) }
            guard Date() < deadline else { throw AwseshStorageError.busy(path: path) }
            usleep(10_000)
        }
        return try body()
    }

    /// The lock awsesh pairs with a single file: `.<name>.sesh.lock` beside it.
    static func lockPath(for path: String) -> String {
        join(parent(path), ".\(name(path)).sesh.lock")
    }
}

/// A private temporary file next to its destination, deleted unless it replaces it.
final class StagedFile {
    private let path: String
    private var replaced = false

    init(_ contents: Data, beside destination: String) throws {
        var template = Array(Files.join(Files.parent(destination), ".sesh-tmp-XXXXXX").utf8CString)
        // mkostemp creates the file with mode 0600.
        let descriptor = mkostemp(&template, O_CLOEXEC)
        guard descriptor >= 0 else { throw Files.ioError(destination) }
        path = String(decoding: template.dropLast().map(UInt8.init(bitPattern:)), as: UTF8.self)
        defer { close(descriptor) }
        let failure: Int32? = contents.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.write(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    return errno
                }
                offset += written
            }
            return fsync(descriptor) == 0 ? nil : errno
        }
        if let failure { throw Files.ioError(destination, failure) }
    }

    func replace(_ destination: String) throws {
        guard rename(path, destination) == 0 else { throw Files.ioError(destination) }
        replaced = true
    }

    deinit {
        if !replaced { unlink(path) }
    }
}

/// A replaced file together with a staged copy of what it held before.
struct FileChange {
    private let path: String
    private let backup: StagedFile?
    private let updated: Data

    /// Replace `path`, provided it still holds `original`.
    static func apply(_ updated: Data, to path: String, replacing original: Data?) throws -> FileChange {
        let backup = try original.map { try StagedFile($0, beside: path) }
        let replacement = try StagedFile(updated, beside: path)
        guard try Files.readIfPresent(path) == original else {
            throw AwseshStorageError.conflict("\(path) changed during the operation")
        }
        try replacement.replace(path)
        return FileChange(path: path, backup: backup, updated: updated)
    }

    fileprivate init(path: String, backup: StagedFile?, updated: Data) {
        self.path = path
        self.backup = backup
        self.updated = updated
    }

    func restore() throws {
        guard try Files.readIfPresent(path) == updated else {
            throw AwseshStorageError.conflict("\(path) changed after the write")
        }
        if let backup {
            try backup.replace(path)
        } else {
            try Files.removeIfPresent(path)
        }
    }
}
