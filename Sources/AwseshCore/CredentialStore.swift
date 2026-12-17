import Foundation

/// Keeps `~/.aws/credentials` and awsesh's credential tracking in step: the
/// counterpart of awsesh's `sesh-credentials`.
///
/// Every change takes the tracking lock, then the preference lock where it's
/// needed, then the AWS file's lock, in the same order as awsesh. If any file
/// can't be written, the ones already written are restored. The lock and
/// preference paths hang off the storage root, so callers must not hold the
/// `Storage` locks.
struct CredentialStore: Sendable {
    let storageDir: String
    let awsDir: String

    struct NewCredential {
        var credentials: RoleCredentials
        var sessionName: String
        var accountId: String
        var accountName: String
        var roleName: String
        var region: String?
        /// Overrides the role's configured profile name.
        var profileName: String?
        /// Used when neither `profileName` nor the role names a profile.
        var fallbackProfile: String?
        /// Also make this the account's preferred role.
        var preferRole = false
    }

    struct AccessSetCredential: Sendable {
        let binding: ProfileBinding
        let credentials: RoleCredentials
        let accountName: String
        let region: String
    }

    // MARK: - Reads

    func state(now: Date = Date()) throws -> CredentialState {
        try StateFile(storageDir: storageDir).read(now: now).state
    }

    // MARK: - Activation

    /// Write a role's credentials to its profile and make it the current
    /// selection. `validate` runs under the lock, after the network call, to
    /// confirm the sign-in hasn't changed; it may only read.
    func set(_ new: NewCredential, validate: () throws -> Void) throws -> ActiveCredential {
        try locked { file in
            let configured = try file.configuredProfile(sessionName: new.sessionName,
                                                        accountName: new.accountName,
                                                        roleName: new.roleName)
            let named = [new.profileName, configured, new.fallbackProfile]
                .compactMap { $0 }.first { !$0.isEmpty }
            let directory = try resolveAwsDirectory(file)
            try validate()
            try verifyAwsDirectory(file, directory, "activation")
            let now = Date()
            var (state, original) = try file.read(now: now)
            try Self.checkExpiration(new.credentials, now: now)

            let record = ActiveCredential(
                profileName: named ?? "default", accountId: new.accountId, accountName: new.accountName,
                roleName: new.roleName, sessionName: new.sessionName,
                expiration: AwseshTime.string(new.credentials.expiration),
                isDefault: named == nil, region: new.region)
            let last = LastSetCredential(
                profileName: record.profileName, accountId: record.accountId,
                accountName: record.accountName, roleName: record.roleName,
                sessionName: record.sessionName, region: record.region, setAt: AwseshTime.string(now))
            state.activate([record]) { .single(activationId: $0, credential: last) }

            try Files.withLock(Files.join(file.root, ".sesh.lock")) {
                try CredentialsFile.write([.init(name: record.profileName, credentials: new.credentials,
                                                 region: record.region)], awsDir: directory) {
                    try file.commitSingle(state, replacing: original, last: last, preferRole: new.preferRole)
                }
            }
            return record
        }
    }

    /// Check that every alias is free, expired, or live for the same member.
    /// Returns the resolved AWS directory for `writeAccessSet` to compare.
    func checkAccessSet(_ bindings: [ProfileBinding]) throws -> String {
        try locked { file in
            let directory = try resolveAwsDirectory(file)
            let now = Date()
            let targets = try Self.targets(bindings, state: file.read(now: now).state, now: now)
            try CredentialsFile.checkCollisions(awsDir: directory, targets: targets)
            return directory
        }
    }

    /// Write all members and the selection as one change, or nothing.
    func writeAccessSet(named name: String, expectedDirectory: String, _ members: [AccessSetCredential],
                        validate: () throws -> Void) throws {
        try locked { file in
            try verifyAwsDirectory(file, expectedDirectory, "access set activation")
            try validate()
            try verifyAwsDirectory(file, expectedDirectory, "access set activation")
            let now = Date()
            var (state, original) = try file.read(now: now)
            let targets = try Self.targets(members.map(\.binding), state: state, now: now)
            let records = try members.map { member in
                try Self.checkExpiration(member.credentials, now: now)
                return ActiveCredential(
                    profileName: member.binding.alias, accountId: member.binding.accountId,
                    accountName: member.accountName, roleName: member.binding.roleName,
                    sessionName: member.binding.sessionName,
                    expiration: AwseshTime.string(member.credentials.expiration),
                    isDefault: false, region: member.region)
            }
            state.activate(records) {
                .accessSet(activationId: $0, name: name, setAt: AwseshTime.string(now), profiles: records)
            }
            let profiles = members.map {
                CredentialsFile.Profile(name: $0.binding.alias, credentials: $0.credentials, region: $0.region)
            }
            try CredentialsFile.write(profiles, awsDir: expectedDirectory, targets: targets) {
                try file.write(state, replacing: original)
            }
        }
    }

    // MARK: - Clearing

    /// Stop tracking one live credential and remove its profile from the AWS
    /// file. The same account and role stays live under other names. Refuses
    /// if the profile has since been given to something else. Expired entries
    /// with the profile's name don't count, and go with it.
    func clear(profileName: String, sessionName: String, accountId: String, roleName: String) throws {
        try locked { file in
            let now = Date()
            let (state, original) = try file.read(now: now)
            let live = state.activeCredentials(now: now).filter { $0.profileName == profileName }
            guard !live.isEmpty else { throw AwseshStorageError.invalid("Active credential not found") }
            guard live.allSatisfy({
                $0.sessionName == sessionName && $0.accountId == accountId && $0.roleName == roleName
            }) else {
                throw AwseshStorageError.conflict(
                    "AWS credentials profile \(profileName) is tracked for a different account, role, or SSO session")
            }
            try remove(profiles: [profileName], from: state, replacing: original, in: file) {
                $0.profileName == profileName
            }
        }
    }

    /// Stop tracking everything from an SSO session and remove its profiles.
    ///
    /// Older awsesh releases could track one profile for two sessions. The
    /// live entry owns it then: awsesh refuses to clear either, which would
    /// leave the user unable to sign out until the profile is reused.
    func clearSession(_ sessionName: String) throws {
        try locked { file in
            let now = Date()
            let (state, original) = try file.read(now: now)
            let mine = state.active.map(\.credential).filter { $0.sessionName == sessionName }
            guard !mine.isEmpty else { return }
            let others = Set(state.activeCredentials(now: now)
                .filter { $0.sessionName != sessionName }.map(\.profileName))
            if let shared = mine.first(where: { $0.isActive(at: now) && others.contains($0.profileName) }) {
                throw AwseshStorageError.conflict(
                    "AWS credentials profile \(shared.profileName) is tracked for a different SSO session")
            }
            let names = Set(mine.map(\.profileName)).subtracting(others)
            try remove(profiles: names.sorted(), from: state, replacing: original, in: file) {
                $0.sessionName == sessionName || names.contains($0.profileName)
            }
        }
    }

    private func remove(profiles: [String], from state: CredentialState, replacing original: Data?,
                        in file: StateFile, where matches: (ActiveCredential) -> Bool) throws {
        var state = state
        state.active.removeAll { matches($0.credential) }
        try CredentialsFile.remove(profiles, awsDir: try resolveAwsDirectory(file)) {
            try file.write(state, replacing: original)
        }
    }

    // MARK: - Helpers

    private func locked<T>(_ body: (StateFile) throws -> T) throws -> T {
        let file = try StateFile(storageDir: storageDir)
        try Files.createDirectory(Files.parent(file.path))
        return try Files.withLock(Files.lockPath(for: file.path)) { try body(file) }
    }

    /// The AWS directory, which must not lead back into awsesh's own storage.
    private func resolveAwsDirectory(_ file: StateFile) throws -> String {
        let directory = try Files.resolveDirectory(awsDir)
        let credentials = try Files.canonicalize(Files.join(directory, "credentials"))
        for path in [directory, credentials].compactMap({ $0 }) where Files.contains(file.root, path) {
            throw AwseshStorageError.unsafePath(path)
        }
        return directory
    }

    private func verifyAwsDirectory(_ file: StateFile, _ expected: String, _ operation: String) throws {
        guard try resolveAwsDirectory(file) == expected else {
            throw AwseshStorageError.conflict("AWS credentials directory changed during \(operation)")
        }
    }

    private static func checkExpiration(_ credentials: RoleCredentials, now: Date) throws {
        guard AwseshTime.milliseconds(credentials.expiration) > AwseshTime.milliseconds(now) else {
            throw AwseshStorageError.invalid("Role credentials expired during activation")
        }
    }

    /// Map each alias to whether its section in the AWS file is awsesh's own.
    /// Only live credentials conflict. An expired one, whoever it was for, is
    /// shown nowhere and can't be cleared, so it gives its profile up.
    private static func targets(_ bindings: [ProfileBinding], state: CredentialState,
                                now: Date) throws -> [String: Bool] {
        try ProfileBinding.validate(bindings, allowEmpty: false)
        try ProfileBinding.validateUniqueAccounts(bindings, previous: [])
        var targets: [String: Bool] = [:]
        for binding in bindings {
            let tracked = state.active.map(\.credential).filter { $0.profileName == binding.alias }
            guard tracked.filter({ $0.isActive(at: now) }).allSatisfy({
                !$0.isDefault && $0.sessionName == binding.sessionName
                    && $0.accountId == binding.accountId && $0.roleName == binding.roleName
            }) else {
                throw AwseshStorageError.conflict(
                    "AWS credentials profile \(binding.alias) is tracked for a different account, role, or SSO session")
            }
            targets[binding.alias] = !tracked.isEmpty
        }
        return targets
    }
}

/// `credentials/active.json` and the preferences a switch updates with it.
private struct StateFile {
    let root: String
    let path: String

    init(storageDir: String) throws {
        try Files.verifyDirectory(storageDir)
        root = try Files.resolveDirectory(storageDir)
        let directory = Files.join(root, "credentials")
        try Files.verifyDirectory(directory)
        path = Files.join(directory, "active.json")
    }

    func read(now: Date) throws -> (state: CredentialState, original: Data?) {
        try Files.verifyDirectory(Files.parent(path))
        func lastSet() throws -> LastSetCredential? {
            let path = Files.join(Files.parent(path), "last-set.json")
            guard let contents = try Files.readIfPresent(path) else { return nil }
            return try? AwseshJSON.decode(LastSetCredential.self, from: contents, path: path)
        }
        guard let original = try Files.readIfPresent(path) else {
            return (.legacy([], last: nil, now: now), nil)
        }
        return (try .decode(original, path: path, legacySelection: lastSet, now: now), original)
    }

    func write(_ state: CredentialState, replacing original: Data?) throws {
        _ = try FileChange.apply(state.encoded(), to: path, replacing: original)
    }

    private func preferencePath(_ key: String) throws -> String {
        let directory = Files.join(root, "preference")
        try Files.verifyDirectory(directory)
        return Files.join(directory, "\(key).json")
    }

    /// An unreadable preference file counts as empty here, as in awsesh, so
    /// that it can't stop the user from switching accounts.
    private func preference(_ contents: Data?) -> JSONObject {
        contents.flatMap { try? AwseshJSON.decoder.decode(JSONObject.self, from: $0) } ?? [:]
    }

    func configuredProfile(sessionName: String, accountName: String, roleName: String) throws -> String? {
        preference(try Files.readIfPresent(preferencePath("profile-names")))
            .strings(at: sessionName, accountName)[roleName]
    }

    /// Remember the switch in the preferences, then write the state. Call with
    /// the preference lock held.
    func commitSingle(_ state: CredentialState, replacing original: Data?,
                      last: LastSetCredential, preferRole: Bool) throws {
        var changes: [FileChange] = []
        func update(_ key: String, _ edit: (inout JSONObject) -> Void) throws {
            let path = try preferencePath(key)
            try Files.createDirectory(Files.parent(path))
            let original = try Files.readIfPresent(path)
            let previous = preference(original)
            var updated = previous
            edit(&updated)
            guard updated != previous else { return }
            changes.append(try .apply(AwseshJSON.encode(updated), to: path, replacing: original))
        }
        do {
            try update("last-profiles") {
                $0.set(.string(last.profileName), at: last.sessionName, last.accountId)
            }
            try update("last-selected") {
                $0["session"] = .string(last.sessionName)
                $0["account"] = .string(last.accountName)
                $0["role"] = .string(last.roleName)
            }
            try update("last-accounts") { $0[last.sessionName] = .string(last.accountId) }
            try update("last-session") { $0["session"] = .string(last.sessionName) }
            if preferRole {
                try update("preferred-roles") {
                    $0.set(.string(last.roleName), at: last.sessionName, last.accountId)
                }
            }
            try write(state, replacing: original)
        } catch {
            throw Files.rollback(changes, after: error)
        }
    }
}
