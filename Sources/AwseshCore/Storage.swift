import Foundation

/// Sessions, tokens, caches and preferences: the counterpart of awsesh's
/// `sesh-storage`. Reads take no locks and create nothing. Writes go through
/// `locked`, which takes the locks the other awsesh frontends take.
struct Storage: Sendable {
    let sessions: String
    let data: String

    init(paths: AwseshPaths) {
        sessions = paths.sessionsDir.path
        data = paths.storageDir.path
    }

    func dataPath(_ components: String...) -> String {
        components.reduce(data, Files.join)
    }

    func preferencePath(_ key: String) -> String { dataPath("preference", "\(key).json") }

    // MARK: - Reads

    /// No directory between the storage root and the file may be a symlink.
    func checkDirectories(_ directory: String) throws {
        var current = directory
        while true {
            try Files.verifyDirectory(current)
            if current == sessions || current == data || current == "/" || current.isEmpty { return }
            current = Files.parent(current)
        }
    }

    func contents(_ path: String) throws -> Data? {
        try checkDirectories(Files.parent(path))
        return try Files.readIfPresent(path)
    }

    func read<T: Decodable>(_ type: T.Type, at path: String) throws -> T? {
        guard let contents = try contents(path) else { return nil }
        return try AwseshJSON.decode(type, from: contents, path: path)
    }

    func preference(_ key: String) throws -> JSONObject {
        try read(JSONObject.self, at: preferencePath(key)) ?? [:]
    }

    /// Every `.json` file below a directory, sorted by path. Symlinks are skipped.
    func jsonFiles(_ directory: String) throws -> [String] {
        try checkDirectories(directory)
        return try Files.list(directory).flatMap { name -> [String] in
            let path = Files.join(directory, name)
            var info = stat()
            guard lstat(path, &info) == 0 else { return [] }
            switch info.st_mode & S_IFMT {
            case S_IFDIR: return try jsonFiles(path)
            case S_IFREG: return name.hasSuffix(".json") ? [path] : []
            default: return []
            }
        }.sorted()
    }

    // MARK: - Writes

    struct Change {
        let path: String
        /// Nil removes the file.
        let contents: Data?

        static func write(_ value: some Encodable, to path: String) throws -> Change {
            Change(path: path, contents: try AwseshJSON.encode(value))
        }

        static func remove(_ path: String) -> Change { Change(path: path, contents: nil) }
    }

    /// Run `body` holding the sessions and data locks, in path order like awsesh.
    /// Both locks belong to the storage root: `body` must not call `locked` again.
    func locked<T>(_ body: () throws -> T) throws -> T {
        var roots: [String] = []
        for root in [sessions, data] {
            try Files.createDirectory(root)
            guard let resolved = try Files.canonicalize(root) else { throw Files.ioError(root, ENOENT) }
            if !roots.contains(resolved) { roots.append(resolved) }
        }
        roots.sort { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        func lock(_ remaining: ArraySlice<String>) throws -> T {
            guard let root = remaining.first else { return try body() }
            return try Files.withLock(Files.join(root, ".sesh.lock")) { try lock(remaining.dropFirst()) }
        }
        return try lock(roots[...])
    }

    /// Apply changes together, restoring the earlier ones if a later one fails.
    /// Call with the storage locks held.
    func commit(_ changes: [Change]) throws {
        // Stage replacements and backups before touching live files, so a full
        // disk or an unwritable directory fails while nothing has changed.
        var prepared: [(path: String, replacement: StagedFile?, backup: StagedFile?)] = []
        for change in changes {
            let original = try contents(change.path)
            if original == nil && change.contents == nil { continue }
            if change.contents != nil { try Files.createDirectory(Files.parent(change.path)) }
            prepared.append((change.path,
                             try change.contents.map { try StagedFile($0, beside: change.path) },
                             try original.map { try StagedFile($0, beside: change.path) }))
        }
        func apply(_ file: StagedFile?, to path: String) throws {
            if let file { try file.replace(path) } else { try Files.removeIfPresent(path) }
        }
        for (index, change) in prepared.enumerated() {
            do {
                try apply(change.replacement, to: change.path)
            } catch {
                let failures = prepared[..<index].reversed().compactMap { applied -> String? in
                    do { try apply(applied.backup, to: applied.path); return nil } catch {
                        return error.localizedDescription
                    }
                }
                throw failures.isEmpty ? error : AwseshStorageError.rollbackFailed(
                    operation: error.localizedDescription, failures: failures)
            }
        }
    }

    /// An edit of one preference file, or nil when it changes nothing.
    /// Call with the storage locks held.
    func preferenceChange(_ key: String, _ edit: (inout JSONObject) -> Void) throws -> Change? {
        let previous = try preference(key)
        var updated = previous
        edit(&updated)
        return updated == previous ? nil : try .write(updated, to: preferencePath(key))
    }

    func updatePreference(_ key: String, _ edit: (inout JSONObject) -> Void) throws {
        try locked {
            if let change = try preferenceChange(key, edit) { try commit([change]) }
        }
    }
}
