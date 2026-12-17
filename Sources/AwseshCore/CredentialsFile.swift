import Foundation

/// Editor for the `~/.aws/credentials` INI file. Only the named sections are
/// replaced; every other byte, including comments, order and line endings,
/// stays as it was. A section runs from its header to the next header, less
/// any comments right above that: they're taken to be about what follows.
public enum CredentialsFile {
    struct Profile {
        let name: String
        let credentials: RoleCredentials
        let region: String?
    }

    public static func listProfiles(awsDir: URL) throws -> [String] {
        var seen = Set<String>()
        return sections(try readFollowingLinks(Files.join(awsDir.path, "credentials")) ?? Data())
            .map(\.name).filter { seen.insert($0).inserted }
    }

    /// Replace the profiles' sections in one write, then run `commit`. If that
    /// throws, the previous contents are restored. `commit` runs under the
    /// credentials file's lock, so it must not edit the file itself.
    ///
    /// `targets` guards an access set: each alias maps to whether awsesh
    /// already tracks it for the same member. Any other use of the name wins.
    static func write(_ profiles: [Profile], awsDir: String, targets: [String: Bool]? = nil,
                      commit: () throws -> Void = {}) throws {
        try profiles.forEach(validate)
        try Files.createDirectory(awsDir)
        try edit(awsDir: awsDir, commit: commit) { original in
            if let targets { try checkCollisions(awsDir: awsDir, credentials: original, targets: targets) }
            let original = original ?? Data()
            let newline = original.range(of: Data("\r\n".utf8)) == nil ? "\n" : "\r\n"
            return replaceSections(in: original, newline: newline,
                                   with: profiles.map { ($0.name, serialize($0, newline: newline)) })
        }
    }

    /// Remove every section with one of the names, then commit as `write` does.
    static func remove(_ names: [String], awsDir: String, commit: () throws -> Void = {}) throws {
        let path = Files.join(awsDir, "credentials")
        guard !names.isEmpty, try Files.canonicalize(path) != nil else { return try commit() }
        try edit(awsDir: awsDir, commit: commit) { original in
            guard let original else { return nil }
            let updated = replaceSections(in: original, newline: "\n", with: names.map { ($0, Data()) })
            return updated == original ? nil : updated
        }
    }

    static func checkCollisions(awsDir: String, targets: [String: Bool]) throws {
        try checkCollisions(awsDir: awsDir,
                            credentials: readFollowingLinks(Files.join(awsDir, "credentials")),
                            targets: targets)
    }

    // MARK: - Editing

    /// The file to replace: a symlinked credentials file is edited where it
    /// really lives, so the link survives.
    private static func resolveTarget(_ path: String) throws -> String {
        if let target = try Files.canonicalize(path) { return target }
        guard !Files.exists(path) else { throw Files.ioError(path, ENOENT) } // dangling link
        return Files.join(try Files.resolveDirectory(Files.parent(path)), Files.name(path))
    }

    private static func readFollowingLinks(_ path: String) throws -> Data? {
        try Files.canonicalize(path).flatMap(Files.readIfPresent)
    }

    private static func edit(awsDir: String, commit: () throws -> Void,
                             update: (Data?) throws -> Data?) throws {
        let path = Files.join(awsDir, "credentials")
        let target = try resolveTarget(path)
        func checkTarget() throws {
            guard try resolveTarget(path) == target else {
                throw AwseshStorageError.conflict("AWS credentials file changed during the operation")
            }
        }
        try Files.verifyRegularFile(target)
        try Files.withLock(Files.lockPath(for: target)) {
            try checkTarget()
            let original = try Files.readIfPresent(target)
            guard let updated = try update(original) else { return try commit() }
            try checkTarget()
            let change = try FileChange.apply(updated, to: target, replacing: original)
            do { try commit() } catch { throw Files.rollback([change], after: error) }
        }
    }

    // MARK: - INI

    /// Section names with the offsets their header line starts on and their
    /// content ends at. Comments that end a section, with the blank lines
    /// between and after them, lie past `end`.
    private static func sections(_ contents: Data) -> [(name: String, offset: Int, end: Int)] {
        let bytes = [UInt8](contents)
        let (tab, space, lf, cr) = (UInt8(9), UInt8(32), UInt8(10), UInt8(13))
        var sections: [(name: String, offset: Int, end: Int)] = []
        var start = 0
        var comments: Int? // where the run of comments and blank lines being read starts
        func endSection(at offset: Int) {
            if !sections.isEmpty { sections[sections.count - 1].end = comments ?? offset }
            comments = nil
        }
        while start < bytes.count {
            let end = bytes[start...].firstIndex { $0 == lf || $0 == cr } ?? bytes.count
            let line = bytes[start..<end]
            let header = line.drop { $0 == tab || $0 == space }
            if header.first == UInt8(ascii: "["), let close = header.firstIndex(of: UInt8(ascii: "]")),
               close > header.startIndex + 1 {
                let rest = header[(close + 1)...].first { $0 != tab && $0 != space }
                if rest == nil || rest == UInt8(ascii: ";") || rest == UInt8(ascii: "#") {
                    let name = String(decoding: header[(header.startIndex + 1)..<close], as: UTF8.self)
                    endSection(at: start)
                    sections.append((AwseshValidation.trimmed(name), start, bytes.count))
                }
            }
            if header.first == UInt8(ascii: ";") || header.first == UInt8(ascii: "#") {
                comments = comments ?? start
            } else if !header.isEmpty {
                comments = nil
            }
            start = end + 1
        }
        endSection(at: bytes.count)
        return sections
    }

    private static func replaceSections(in original: Data, newline: String,
                                        with replacements: [(name: String, contents: Data)]) -> Data {
        let sections = sections(original)
        // Compare names by bytes: Swift strings equate different encodings of "å".
        var pending = replacements.map { (name: Array($0.name.utf8), contents: $0.contents) }
        var updated = Data(original.prefix(sections.first?.offset ?? original.count))
        for (index, section) in sections.enumerated() {
            let name = Array(section.name.utf8)
            let next = index + 1 < sections.count ? sections[index + 1].offset : original.count
            var kept = section.offset
            if let match = pending.firstIndex(where: { $0.name == name }) {
                // Later duplicates of the section are dropped.
                updated.append(pending[match].contents)
                pending[match].contents = Data()
                kept = section.end
            }
            updated.append(original.dropFirst(kept).prefix(next - kept))
        }
        for (_, contents) in pending where !contents.isEmpty {
            if let last = updated.last, last != UInt8(ascii: "\n") { updated.append(Data(newline.utf8)) }
            updated.append(contents)
        }
        return updated
    }

    private static func serialize(_ profile: Profile, newline: String) -> Data {
        var lines = [
            "[\(profile.name)]",
            "aws_access_key_id = \(profile.credentials.accessKeyId)",
            "aws_secret_access_key = \(profile.credentials.secretAccessKey)",
            "aws_session_token = \(profile.credentials.sessionToken)",
        ]
        if let region = profile.region, !region.isEmpty { lines.append("region = \(region)") }
        return Data((lines + ["", ""]).joined(separator: newline).utf8)
    }

    /// Anything that could end a line or a header would corrupt the file.
    private static func validate(_ profile: Profile) throws {
        // Scalars, because Swift treats "\r\n" as one character.
        func breaksLine(_ value: String) -> Bool {
            value.unicodeScalars.contains { ["\0", "\r", "\n", "\u{2028}", "\u{2029}"].contains($0) }
        }
        guard !profile.name.isEmpty, AwseshValidation.trimmed(profile.name) == profile.name,
              !profile.name.unicodeScalars.contains("]"), !breaksLine(profile.name) else {
            throw AwseshStorageError.invalid("Invalid CLI profile name")
        }
        let credentials = profile.credentials
        for value in [credentials.accessKeyId, credentials.secretAccessKey, credentials.sessionToken]
        where AwseshValidation.trimmed(value).isEmpty || breaksLine(value) {
            throw AwseshStorageError.invalid("SSO returned invalid credentials")
        }
        if let region = profile.region, breaksLine(region) {
            throw AwseshStorageError.invalid("Invalid AWS region")
        }
    }

    // MARK: - Collisions

    private static func checkCollisions(awsDir: String, credentials: Data?,
                                        targets: [String: Bool]) throws {
        for (name, _, _) in sections(credentials ?? Data()) where targets[name] == false {
            throw AwseshStorageError.conflict(
                "AWS credentials profile \(name) already exists and is not tracked for this access set member")
        }
        let config = try readFollowingLinks(Files.join(awsDir, "config")) ?? Data()
        for (name, _, _) in sections(config) {
            guard let profile = configProfile(name), targets[profile] != nil else { continue }
            throw AwseshStorageError.conflict("AWS config profile \(profile) already exists")
        }
    }

    /// The profile a `[profile name]` header in `~/.aws/config` defines.
    private static func configProfile(_ section: String) -> String? {
        let scalars = section.unicodeScalars
        let prefix = "profile".unicodeScalars
        guard scalars.starts(with: prefix) else { return nil }
        let rest = scalars.dropFirst(prefix.count)
        guard let first = rest.first, AwseshValidation.isSpace(first) else { return nil }
        var name = rest.drop(while: AwseshValidation.isSpace)
        guard !name.isEmpty else { return nil }
        for quote in ["'", "\""] as [Unicode.Scalar]
        where name.count > 1 && name.first == quote && name.last == quote {
            name = name.dropFirst().dropLast()
            break
        }
        return String(name)
    }
}
