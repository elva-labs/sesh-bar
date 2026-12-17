import Foundation

/// One account and role in an access set, and the CLI profile it's assumed as.
public struct AccessSetMember: Hashable, Sendable, Identifiable {
    /// The profile name in `~/.aws/credentials`, unique within the set.
    public var alias: String
    public var sessionName: String
    public var accountId: String
    /// For display, from the account cache. Not part of the saved set.
    public var accountName: String?
    public var roleName: String
    public var id: String { alias }

    public init(alias: String, sessionName: String, accountId: String,
                accountName: String? = nil, roleName: String) {
        self.alias = alias
        self.sessionName = sessionName
        self.accountId = accountId
        self.accountName = accountName
        self.roleName = roleName
    }

    var binding: ProfileBinding {
        ProfileBinding(alias: alias, sessionName: sessionName, accountId: accountId, roleName: roleName)
    }
}

public struct AccessSet: Hashable, Sendable, Identifiable {
    public let name: String
    public let members: [AccessSetMember]
    /// Whether this set is what was activated last and still has live profiles.
    public let isCurrent: Bool
    /// The set's live credentials while it's current, otherwise empty.
    public let liveProfiles: [CredentialInfo]
    public var id: String { name }

    /// The members that are live as the set defines them now. Fewer than
    /// `members` when some expired, or the set was edited since it was assumed.
    public var liveMembers: [AccessSetMember] {
        members.filter { member in
            liveProfiles.contains {
                $0.profileName == member.alias && $0.sessionName == member.sessionName
                    && $0.accountId == member.accountId && $0.roleName == member.roleName
            }
        }
    }

    var definition: AccessSetDefinition {
        AccessSetDefinition(name: name, profiles: members.map(\.binding))
    }
}

public struct AccessSetList: Hashable, Sendable {
    /// A set that couldn't be read. `file` is its name in the access-set folder.
    public struct Unreadable: Hashable, Sendable {
        public let file: String
        public let message: String
    }

    public let sets: [AccessSet]
    public let unreadable: [Unreadable]
}

extension AwseshService {
    /// All access sets, in the order awsesh lists them. Never throws: files that can't be read
    /// are reported next to the ones that can.
    public func accessSets() -> AccessSetList {
        var definitions: [AccessSetDefinition] = []
        var unreadable: [AccessSetList.Unreadable] = []
        do {
            for file in try store.accessSets.files() {
                do {
                    if let definition = try store.accessSets.read(file) { definitions.append(definition) }
                } catch {
                    unreadable.append(.init(file: file, message: error.localizedDescription))
                }
            }
        } catch {
            unreadable.append(.init(file: store.accessSets.directory, message: error.localizedDescription))
        }

        var current: (name: String, live: [CredentialInfo])?
        if case .accessSet(let name, let live, _)? = try? currentSelection() { current = (name, live) }
        var accountNames: [String: [String: String]] = [:]
        for session in Set(definitions.flatMap(\.profiles).map(\.sessionName)) {
            let accounts = (try? store.accountCache(sessionName: session))?.accounts ?? []
            accountNames[session] = Dictionary(
                accounts.filter { !$0.name.isEmpty }.map { ($0.accountId, $0.name) },
                uniquingKeysWith: { _, last in last })
        }
        return AccessSetList(sets: definitions.map { definition in
            AccessSet(name: definition.name, members: definition.profiles.map {
                AccessSetMember(alias: $0.alias, sessionName: $0.sessionName, accountId: $0.accountId,
                                accountName: accountNames[$0.sessionName]?[$0.accountId], roleName: $0.roleName)
            }, isCurrent: current?.name == definition.name,
               liveProfiles: current?.name == definition.name ? current?.live ?? [] : [])
        }, unreadable: unreadable)
    }

    /// Create an access set, or replace `original`, also to rename it. Fails
    /// if another client changed the original in the meantime.
    public func saveAccessSet(name: String, members: [AccessSetMember], original: AccessSet? = nil) throws {
        let definition = AccessSetDefinition(name: name, profiles: members.map(\.binding))
        try AwseshValidation.accessSetName(name)
        try ProfileBinding.validate(definition.profiles, allowEmpty: true)
        for member in members {
            guard let session = try store.session(named: member.sessionName) else {
                throw AccessSetError.unknownSession(alias: member.alias, session: member.sessionName)
            }
            do { try AwseshValidation.region(session.defaultRegion) } catch {
                throw AccessSetError.invalidSessionRegion(session.name)
            }
        }
        try store.accessSets.save(definition, original: original?.definition)
    }

    /// Delete an access set's definition. Its live credentials stay.
    public func removeAccessSet(_ original: AccessSet) throws {
        try store.accessSets.remove(original.definition)
    }

    /// Assume every member of a set, or none: all credentials are fetched
    /// first and written as one change. Never touches `[default]`.
    ///
    /// Throws `AwseshServiceError.notSignedIn` naming the SSO session when one
    /// needs a sign-in, and `AccessSetError.memberFailed` for other failures.
    @discardableResult
    public func assumeAccessSet(named name: String) async throws -> String {
        guard let set = try store.accessSets.get(name) else { throw AccessSetError.notFound(name) }
        guard !set.profiles.isEmpty else { throw AccessSetError.empty }
        // Refuse a name used by anything else before contacting AWS.
        let directory = try store.credentials.checkAccessSet(set.profiles)

        var signIns: [String: SignIn] = [:]
        for member in set.profiles where signIns[member.sessionName] == nil {
            guard try store.session(named: member.sessionName) != nil else {
                throw AccessSetError.unknownSession(alias: member.alias, session: member.sessionName)
            }
            signIns[member.sessionName] = try requireSignIn(member.sessionName)
        }
        let members = set.profiles.map { PreparedMember(binding: $0, signIn: signIns[$0.sessionName]!) }

        // List a session's accounts once, however many of its members are unknown.
        let incomplete = try members.filter { member in
            try !cachedAccounts(member.signIn).contains { $0.accountId == member.binding.accountId }
        }
        let refreshes = Dictionary(grouping: incomplete, by: \.binding.sessionName).compactMap(\.value.first)
        _ = try await forEach(refreshes) { member in
            let accounts = try await request(member.signIn) {
                try await $0.listAccounts(token: member.signIn.token.token)
            }
            try saveAccounts(accounts, for: member.signIn)
        }
        let accounts = try await forEach(members) { member in
            guard let account = try cachedAccounts(member.signIn)
                .first(where: { $0.accountId == member.binding.accountId }) else {
                throw AwseshServiceError.unknownAccount(member.binding.accountId)
            }
            _ = try await resolveRole(member.binding.roleName, account: account, signIn: member.signIn)
            let region = try preferredRegion(of: account.accountId, signIn: member.signIn)
            try AwseshValidation.region(region)
            return (name: account.name, region: region)
        }
        let credentials = try await forEach(members) { member in
            let credentials = try await request(member.signIn) {
                try await $0.getCredentials(token: member.signIn.token.token,
                                            accountId: member.binding.accountId,
                                            roleName: member.binding.roleName)
            }
            guard credentials.expiration > Date() else {
                throw AwseshStorageError.invalid("SSO returned expired credentials")
            }
            return credentials
        }

        try store.credentials.writeAccessSet(
            named: name, expectedDirectory: directory,
            zip(members, zip(accounts, credentials)).map { member, fetched in
                CredentialStore.AccessSetCredential(binding: member.binding, credentials: fetched.1,
                                                    accountName: fetched.0.name, region: fetched.0.region)
            }
        ) {
            guard try store.accessSets.get(name) == set else { throw AccessSetError.changed(name) }
            for signIn in signIns.values { try verify(signIn) }
        }
        return "Assumed \(name) — \(set.profiles.count) profile\(set.profiles.count == 1 ? "" : "s")"
    }

    private struct PreparedMember: Sendable {
        let binding: ProfileBinding
        let signIn: SignIn
    }

    /// Run `body` for all members at once and return the results in order.
    /// Waits for every member so that the error to show doesn't depend on
    /// timing: a missing sign-in first, since the user can act on that, then
    /// the first member that failed.
    private func forEach<T: Sendable>(
        _ members: [PreparedMember], _ body: @escaping @Sendable (PreparedMember) async throws -> T
    ) async throws -> [T] {
        let results = await withTaskGroup(of: (Int, Result<T, Error>).self) { group in
            for (index, member) in members.enumerated() {
                group.addTask {
                    do { return (index, .success(try await body(member))) } catch { return (index, .failure(error)) }
                }
            }
            var results = [Result<T, Error>?](repeating: nil, count: members.count)
            for await (index, result) in group { results[index] = result }
            return results.compactMap { $0 }
        }
        try Task.checkCancellation()
        let failures = zip(members, results).compactMap { member, result -> (PreparedMember, Error)? in
            if case .failure(let error) = result { return (member, error) }
            return nil
        }
        for case (_, let error as AwseshServiceError) in failures {
            if case .notSignedIn = error { throw error }
        }
        if let (member, error) = failures.first {
            throw AccessSetError.memberFailed(
                alias: member.binding.alias, session: member.binding.sessionName,
                accountId: member.binding.accountId, role: member.binding.roleName,
                reason: error.localizedDescription)
        }
        return try results.map { try $0.get() }
    }
}
