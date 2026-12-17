import Foundation

/// File-level façade over awsesh's shared state, compatible with the files the
/// awsesh CLI and desktop app (1.6 and later) read and write. Older layouts
/// are still read, and migrated the way awsesh migrates them.
public struct AwseshStore: Sendable {
    public let paths: AwseshPaths
    let storage: Storage
    let credentials: CredentialStore
    let accessSets: AccessSetStore

    public init(paths: AwseshPaths = .standard()) {
        self.paths = paths
        self.storage = Storage(paths: paths)
        self.credentials = CredentialStore(storageDir: paths.storageDir.path, awsDir: paths.awsDir.path)
        self.accessSets = AccessSetStore(directory: paths.configDir.appending(path: "profile-groups").path)
    }

    // MARK: - Records by name

    /// Sessions and account caches are filed under the SHA-256 of their name.
    private func indexedPath(_ directory: String, _ name: String) -> String {
        Files.join(Files.join(directory, "by-name"), "\(sha256Hex(name)).json")
    }

    /// Where versions before 1.6 kept them, if the name could be a file name.
    private func legacyPath(_ directory: String, _ name: String) -> String? {
        let unsafe: [Unicode.Scalar] = ["/", "\\", "\0"]
        guard name.utf8.count <= 250, !name.unicodeScalars.contains(where: unsafe.contains) else { return nil }
        return Files.join(directory, "\(name).json")
    }

    /// The record as stored, so unknown fields can be carried over on save.
    private func indexedSession(_ name: String) throws -> (record: JSONObject, session: SSOSession)? {
        let path = indexedPath(storage.sessions, name)
        guard let record = try storage.read(SessionRecord.self, at: path) else { return nil }
        guard record.session.name == name else { throw AwseshStorageError.sessionNameMismatch(path: path) }
        return (record.fields, record.session)
    }

    private func legacySession(_ name: String) throws
        -> (path: String, record: JSONObject, session: SSOSession)? {
        // A file system that ignores case can resolve the path to another session.
        guard let path = legacyPath(storage.sessions, name),
              let record = try storage.read(SessionRecord.self, at: path),
              record.session.name == name else { return nil }
        return (path, record.fields, record.session)
    }

    private struct SessionRecord: Decodable {
        let fields: JSONObject
        let session: SSOSession
        init(from decoder: Decoder) throws {
            fields = try JSONObject(from: decoder)
            session = try SSOSession(from: decoder)
        }
    }

    // MARK: - Sessions (config dir)

    /// Every session, sorted by name. The indexed file wins over a legacy one.
    public func listSessions() throws -> [SSOSession] {
        var sessions: [String: SSOSession] = [:]
        for path in try storage.jsonFiles(storage.sessions) {
            guard let session = try storage.read(SSOSession.self, at: path) else { continue }
            if sessions[session.name] == nil || path == indexedPath(storage.sessions, session.name) {
                sessions[session.name] = session
            }
        }
        return sessions.values.sorted { $0.name < $1.name }
    }

    public func session(named name: String) throws -> SSOSession? {
        try indexedSession(name)?.session ?? legacySession(name)?.session
    }

    /// Save the indexed record. A legacy record is replaced by it, and its
    /// account cache moves along. `creating` refuses a name already in use.
    public func saveSession(_ session: SSOSession, creating: Bool = false) throws {
        try AwseshValidation.sessionName(session.name)
        try storage.locked {
            let legacy = try legacySession(session.name)
            let existing = try indexedSession(session.name)?.record ?? legacy?.record
            if creating, existing != nil {
                throw AwseshStorageError.conflict("A session named \(session.name) already exists")
            }
            let previous = existing ?? [:]
            var changes: [Storage.Change] = [
                try .write(previous.overlaid(with: JSONObject(encoding: session)),
                           to: indexedPath(storage.sessions, session.name)),
            ]
            if let legacy {
                let cachePath = accountCachePath(session.name)
                if try storage.contents(cachePath) == nil, let cache = try legacyAccountCache(session.name) {
                    changes.append(try .write(cache, to: cachePath))
                }
                changes.append(.remove(legacy.path))
            }
            try storage.commit(changes)
        }
    }

    /// Remove the session record in both layouts. Caches and preferences stay,
    /// so adding the session again finds them.
    public func removeSession(named name: String) throws {
        try storage.locked {
            var changes: [Storage.Change] = []
            if try indexedSession(name) != nil {
                changes.append(.remove(indexedPath(storage.sessions, name)))
            }
            if let legacy = try legacySession(name) { changes.append(.remove(legacy.path)) }
            try storage.commit(changes)
        }
    }

    // MARK: - Token cache

    private func tokenPath(_ startUrl: String) -> String {
        storage.dataPath("token", "\(startUrlHash(startUrl)).json")
    }

    /// Only returns a token that hasn't expired. Use `tokenIncludingExpired`
    /// for the raw cache.
    public func token(startUrl: String) throws -> TokenCache? {
        guard let cache = try tokenIncludingExpired(startUrl: startUrl), cache.isValid else { return nil }
        return cache
    }

    public func tokenIncludingExpired(startUrl: String) throws -> TokenCache? {
        let path = tokenPath(startUrl)
        guard let token = try storage.read(TokenCache.self, at: path) else { return nil }
        guard token.startUrl == startUrl else { throw AwseshStorageError.tokenUrlMismatch(path: path) }
        return token
    }

    /// Store the result of a sign-in under a fresh `signInId`, even if AWS
    /// returned the same token as before.
    @discardableResult
    public func saveToken(_ cache: TokenCache) throws -> TokenCache {
        var cache = cache
        cache.signInId = UUID().uuidString.lowercased()
        try storage.locked { try storage.commit([.write(cache, to: tokenPath(cache.startUrl))]) }
        return cache
    }

    public func removeToken(startUrl: String) throws {
        try storage.locked { try storage.commit([.remove(tokenPath(startUrl))]) }
    }

    /// Drop a token AWS rejected, unless a new sign-in has replaced it meanwhile.
    func removeToken(rejected token: TokenCache) throws {
        try storage.locked {
            guard try tokenIncludingExpired(startUrl: token.startUrl) == token else { return }
            try storage.commit([.remove(tokenPath(token.startUrl))])
        }
    }

    // MARK: - Account cache

    private func accountCachePath(_ name: String) -> String {
        indexedPath(storage.dataPath("accounts"), name)
    }

    private func legacyAccountCache(_ name: String) throws -> AccountCache? {
        try legacyPath(storage.dataPath("accounts"), name)
            .flatMap { try storage.read(AccountCache.self, at: $0) }
    }

    /// The cache as stored. Its roles may belong to an earlier sign-in; see
    /// `AccountCache.roleScope`.
    public func accountCache(sessionName: String) throws -> AccountCache? {
        if let cache = try storage.read(AccountCache.self, at: accountCachePath(sessionName)) { return cache }
        return try legacySession(sessionName) == nil ? nil : legacyAccountCache(sessionName)
    }

    public func saveAccountCache(_ cache: AccountCache, sessionName: String) throws {
        try storage.locked { try storage.commit([.write(cache, to: accountCachePath(sessionName))]) }
    }

    /// Update the cache with something fetched under `scope`, provided that
    /// sign-in is still the current one. Returns nil otherwise. A cache that
    /// can't be decoded counts as missing, so that a refresh repairs it.
    func updateAccountCache(sessionName: String, scope: String,
                            _ update: (AccountCache?) throws -> AccountCache) throws -> AccountCache? {
        try storage.locked {
            guard try isCurrent(scope: scope, sessionName: sessionName) else { return nil }
            let cache: AccountCache?
            do { cache = try accountCache(sessionName: sessionName) } catch AwseshStorageError.invalidJSON { cache = nil }
            let updated = try update(cache)
            try storage.commit([.write(updated, to: accountCachePath(sessionName))])
            return updated
        }
    }

    /// Whether the session still has the valid sign-in that `scope` stands for.
    func isCurrent(scope: String, sessionName: String) throws -> Bool {
        guard let session = try session(named: sessionName),
              let token = try token(startUrl: session.startUrl) else { return false }
        return token.roleScope(for: session) == scope
    }

    // MARK: - Preferences

    public func lastSelected() throws -> LastSelected {
        let fields = try storage.preference("last-selected")
        return LastSelected(session: fields["session"]?.string, account: fields["account"]?.string,
                            role: fields["role"]?.string)
    }

    public func lastSession() throws -> String? {
        try storage.preference("last-session")["session"]?.string
    }

    public func lastAccount(sessionName: String) throws -> String? {
        try storage.preference("last-accounts")[sessionName]?.string
    }

    /// The profile each account was last switched to, by account ID.
    public func lastProfiles(sessionName: String) throws -> [String: String] {
        try storage.preference("last-profiles").strings(at: sessionName)
    }

    public func preferredRoles(sessionName: String) throws -> [String: String] {
        try storage.preference("preferred-roles").strings(at: sessionName)
    }

    public func savePreferredRole(_ roleName: String, sessionName: String, accountId: String) throws {
        try storage.updatePreference("preferred-roles") {
            $0.set(.string(roleName), at: sessionName, accountId)
        }
    }

    public func preferredRegions(sessionName: String) throws -> [String: String] {
        try storage.preference("preferred-regions").strings(at: sessionName)
    }

    public func savePreferredRegion(_ region: String, sessionName: String, accountId: String) throws {
        try storage.updatePreference("preferred-regions") {
            $0.set(.string(region), at: sessionName, accountId)
        }
    }

    public func removePreferredRegion(sessionName: String, accountId: String) throws {
        try storage.updatePreference("preferred-regions") { $0.set(nil, at: sessionName, accountId) }
    }

    /// Configured profile names by role. awsesh keys these by account name.
    public func profileNames(sessionName: String, accountName: String) throws -> [String: String] {
        try storage.preference("profile-names").strings(at: sessionName, accountName)
            .filter { !$0.value.isEmpty }
    }

    public func profileName(sessionName: String, accountName: String, roleName: String) throws -> String? {
        try profileNames(sessionName: sessionName, accountName: accountName)[roleName]
    }

    public func saveProfileName(_ profileName: String, sessionName: String, accountName: String, roleName: String) throws {
        try AwseshValidation.profileName(profileName)
        try storage.updatePreference("profile-names") {
            $0.set(.string(profileName), at: sessionName, accountName, roleName)
        }
    }

    public func removeProfileName(sessionName: String, accountName: String, roleName: String) throws {
        try storage.updatePreference("profile-names") { $0.set(nil, at: sessionName, accountName, roleName) }
    }

    /// Save an account's settings as one change, after checking them all.
    ///
    /// Empty region and profile names clear theirs. A value that's already
    /// stored is left alone rather than checked, so a name from before the
    /// current rules doesn't block the other settings.
    func savePreferences(sessionName: String, accountId: String, accountName: String,
                         defaultRole: String?, region: String?, profileNamesByRole: [String: String]) throws {
        try storage.locked {
            let names = try storage.preference("profile-names").strings(at: sessionName, accountName)
            let changedNames = profileNamesByRole.filter { $0.value != names[$0.key] ?? "" }
            for name in changedNames.values where !name.isEmpty { try AwseshValidation.profileName(name) }
            let previousRegion = try preferredRegions(sessionName: sessionName)[accountId]
            if let region, !region.isEmpty, region != previousRegion { try AwseshValidation.region(region) }

            let changes = [
                try storage.preferenceChange("preferred-roles") {
                    guard let defaultRole, !defaultRole.isEmpty else { return }
                    $0.set(.string(defaultRole), at: sessionName, accountId)
                },
                try storage.preferenceChange("preferred-regions") {
                    guard let region else { return }
                    $0.set(region.isEmpty ? nil : .string(region), at: sessionName, accountId)
                },
                try storage.preferenceChange("profile-names") {
                    for (role, name) in changedNames {
                        $0.set(name.isEmpty ? nil : .string(name), at: sessionName, accountName, role)
                    }
                },
            ]
            try storage.commit(changes.compactMap { $0 })
        }
    }

    // MARK: - Credentials

    /// Tracked credentials that haven't expired, oldest activation first.
    public func activeCredentials() throws -> [ActiveCredential] {
        let now = Date()
        return try credentials.state(now: now).activeCredentials(now: now)
    }

    /// What was activated last, or nil once it has expired or been cleared.
    public func currentSelection() throws -> CurrentCredentialSelection? {
        let now = Date()
        return try credentials.state(now: now).currentSelection(now: now)
    }
}

extension ISO8601DateFormatter {
    public static let awseshMillis: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    public static let awseshLenient = ISO8601DateFormatter()

    public func dateLenient(from string: String) -> Date? { AwseshTime.date(string) }
}
