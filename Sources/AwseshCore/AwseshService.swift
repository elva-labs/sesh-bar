import Foundation

/// UI-facing view models.
public struct SessionInfo: Hashable, Sendable {
    public let name: String
    public let startUrl: String
    public let ssoRegion: String
    public let defaultRegion: String
    public let authenticated: Bool
    public let tokenExpires: Date?
    /// The `~/.aws/credentials` profile this session's switches write to,
    /// unless an account's role names its own.
    public let profileName: String
}

public struct AccountInfo: Hashable, Sendable, Identifiable {
    public let accountId: String
    public let name: String
    /// Empty until they've been fetched under the current sign-in.
    public let roles: [String]
    /// False when `roles` still has to be fetched; see `loadRoles`.
    public let rolesLoaded: Bool
    public let preferredRole: String?
    public let preferredRegion: String?
    /// Configured CLI profile names by role, whether or not roles are loaded.
    public let profileNames: [String: String]
    public let starred: Bool
    public var id: String { accountId }

    /// The role a switch uses unless told otherwise, or nil while no roles are loaded.
    public var defaultRole: String? { AwseshCore.defaultRole(of: roles, preferred: preferredRole) }
}

public struct CredentialInfo: Hashable, Sendable {
    public let profileName: String
    public let accountId: String
    public let accountName: String
    public let roleName: String
    public let sessionName: String
    public let expiration: String?
    public let isDefault: Bool
    public let region: String?

    init(_ credential: ActiveCredential) {
        profileName = credential.profileName
        accountId = credential.accountId
        accountName = credential.accountName
        roleName = credential.roleName
        sessionName = credential.sessionName
        expiration = credential.expiration
        isDefault = credential.isDefault || credential.profileName == "default"
        region = credential.region
    }
}

/// What the user activated last, as far as it's still live.
public enum SelectionInfo: Hashable, Sendable {
    case single(CredentialInfo)
    /// The set's live profiles, out of the `memberCount` it was assumed with.
    case accessSet(name: String, live: [CredentialInfo], memberCount: Int)
    /// Independent profiles with no single current one.
    case profiles([CredentialInfo])
}

public enum AwseshServiceError: LocalizedError {
    case unknownSession(String)
    case notSignedIn(String)
    /// The sign-in was replaced or removed while a request was under way.
    case signInChanged(String)
    case unknownAccount(String)
    case noRole(String)
    case roleUnavailable(role: String, account: String)
    case loginTimedOut(String)
    case nothingActive

    public var errorDescription: String? {
        switch self {
        case .unknownSession(let name): return "Unknown awsesh session: \(name)"
        case .notSignedIn(let name): return "Not signed in to \(name). Sign in first."
        case .signInChanged(let name): return "The sign-in to \(name) changed meanwhile. Try again."
        case .unknownAccount(let name): return "Unknown account: \(name)"
        case .noRole(let account): return "No role available for \(account)"
        case .roleUnavailable(let role, let account): return "Role \(role) is not available for \(account)"
        case .loginTimedOut(let name): return "Sign-in to \(name) timed out or was denied"
        case .nothingActive: return "No active AWS session"
        }
    }
}

/// Orchestrates the shared store and the SSO network calls.
public struct AwseshService: Sendable {
    public let store: AwseshStore
    public let starred: StarredStore
    public let sessionProfiles: SessionProfileStore
    let providerFactory: @Sendable (String) -> any SSOProviding

    public init(store: AwseshStore = AwseshStore(),
                starred: StarredStore = .standard(),
                sessionProfiles: SessionProfileStore = .standard(),
                providerFactory: @escaping @Sendable (String) -> any SSOProviding = { SSOService(region: $0) }) {
        self.store = store
        self.starred = starred
        self.sessionProfiles = sessionProfiles
        self.providerFactory = providerFactory
    }

    // MARK: - Reads (no network)

    public func sessions() throws -> [SessionInfo] {
        try store.listSessions().map { session in
            let token = try? store.token(startUrl: session.startUrl)
            return SessionInfo(name: session.name, startUrl: session.startUrl,
                               ssoRegion: session.ssoRegion, defaultRegion: session.defaultRegion,
                               authenticated: token != nil,
                               tokenExpires: token?.expiresAt,
                               profileName: sessionProfiles.profile(session: session.name) ?? "default")
        }
    }

    public func current() throws -> [CredentialInfo] {
        try store.activeCredentials().map(CredentialInfo.init)
    }

    /// What was activated last, in this app or another awsesh client.
    public func currentSelection() throws -> SelectionInfo? {
        switch try store.currentSelection() {
        case .single(let credential): return .single(CredentialInfo(credential))
        case .accessSet(let name, _, let members, let live):
            return .accessSet(name: name, live: live.map(CredentialInfo.init), memberCount: members.count)
        case .profiles(let credentials): return .profiles(credentials.map(CredentialInfo.init))
        case nil: return nil
        }
    }

    public func accounts(session sessionName: String) throws -> [AccountInfo] {
        guard let session = try store.session(named: sessionName),
              let cache = try store.accountCache(sessionName: sessionName) else { return [] }
        let scope = try store.token(startUrl: session.startUrl)?.roleScope(for: session)
        let roles = try store.preferredRoles(sessionName: sessionName)
        let regions = try store.preferredRegions(sessionName: sessionName)
        let names = try store.storage.preference("profile-names")
        let starredIds = starred.starredIds(session: sessionName)
        return cache.scoped(to: scope).accounts.map { account in
            AccountInfo(accountId: account.accountId, name: account.name,
                        roles: account.roles, rolesLoaded: account.rolesLoaded,
                        preferredRole: roles[account.accountId],
                        preferredRegion: regions[account.accountId],
                        profileNames: names.strings(at: sessionName, account.name).filter { !$0.value.isEmpty },
                        starred: starredIds.contains(account.accountId))
        }
    }

    // MARK: - Network operations

    /// Refresh a session's accounts (and each account's roles) from AWS,
    /// then persist the cache. Returns the merged view.
    ///
    /// If AWS fails partway, what was fetched is kept, accounts not reached
    /// keep the roles they had, and the error is thrown.
    public func refreshAccounts(session sessionName: String) async throws -> [AccountInfo] {
        let signIn = try requireSignIn(sessionName)
        let failure = try await request(signIn) { provider in
            var accounts = try await provider.listAccounts(token: signIn.token.token)
            var failure: Error?
            for i in accounts.indices where !accounts[i].rolesLoaded {
                do {
                    accounts[i].roles = try await provider.listRoles(token: signIn.token.token,
                                                                     accountId: accounts[i].accountId)
                    accounts[i].rolesLoaded = true
                } catch where !isTokenRejection(error) {
                    failure = error
                    break
                }
            }
            try saveAccounts(accounts, for: signIn)
            return failure
        }
        if let failure { throw failure }
        return try self.accounts(session: sessionName)
    }

    /// Fetch an account's roles unless they're already loaded.
    @discardableResult
    public func loadRoles(session sessionName: String, accountId: String,
                          refresh: Bool = false) async throws -> AccountInfo {
        let signIn = try requireSignIn(sessionName)
        guard let account = try cachedAccounts(signIn).first(where: { $0.accountId == accountId }) else {
            throw AwseshServiceError.unknownAccount(accountId)
        }
        if refresh || !account.rolesLoaded { _ = try await fetchRoles(accountId: accountId, for: signIn) }
        guard let info = try accounts(session: sessionName).first(where: { $0.accountId == accountId }) else {
            throw AwseshServiceError.unknownAccount(accountId)
        }
        return info
    }

    /// Switch to the given account and role, leaving other profiles live.
    ///
    /// Without a role, the preferred one is used if it's available, otherwise
    /// the most privileged. The region falls back to the account's preference,
    /// then to the session's default. The profile is the role's own name if
    /// set, else the session's, else `default`.
    @discardableResult
    public func setCredentials(session sessionName: String, account accountRef: String,
                               role: String? = nil, region: String? = nil) async throws -> String {
        let signIn = try requireSignIn(sessionName)
        let cached = try cachedAccounts(signIn)
        guard let account = cached.first(where: { $0.accountId == accountRef })
                ?? cached.first(where: { $0.name == accountRef }) else {
            throw AwseshServiceError.unknownAccount(accountRef)
        }
        let roleName = try await resolveRole(role.flatMap(nonEmpty), account: account, signIn: signIn)
        let credentials = try await request(signIn) {
            try await $0.getCredentials(token: signIn.token.token, accountId: account.accountId,
                                        roleName: roleName)
        }
        let result = try store.credentials.set(
            .init(credentials: credentials, sessionName: sessionName,
                  accountId: account.accountId, accountName: account.name, roleName: roleName,
                  region: region.flatMap(nonEmpty) ?? preferredRegion(of: account.accountId, signIn: signIn),
                  fallbackProfile: sessionProfiles.profile(session: sessionName), preferRole: true),
            validate: { try verify(signIn) })
        return "Switched to \(account.name) (\(roleName)) — profile \"\(result.profileName)\""
    }

    /// Begin the device-code sign-in. The caller shows `userCode` and opens
    /// `verificationUriComplete`, then calls `awaitToken`.
    public func startLogin(session sessionName: String) async throws -> SSOLoginInfo {
        let session = try requireSession(sessionName)
        return try await providerFactory(session.ssoRegion).startLogin(startUrl: session.startUrl)
    }

    /// Poll until the user approves in the browser, the device code expires,
    /// or the task is cancelled. Persists the token on success.
    public func awaitToken(session sessionName: String, login: SSOLoginInfo) async throws {
        let session = try requireSession(sessionName)
        let provider = providerFactory(session.ssoRegion)
        while Date() < login.expiresAt {
            try Task.checkCancellation()
            try await Task.sleep(nanoseconds: UInt64(login.interval) * 1_000_000_000)
            if let result = try await provider.pollForToken(login) {
                try store.saveToken(TokenCache(token: result.token,
                                               expiresAt: result.expiresAt,
                                               startUrl: session.startUrl))
                return
            }
        }
        throw AwseshServiceError.loginTimedOut(sessionName)
    }

    // MARK: - Session management

    /// A nil profile leaves the session's profile as is; empty or
    /// "default" resets it to `[default]`. `creating` refuses a name already in use.
    public func saveSession(_ session: SSOSession, profileName: String? = nil, creating: Bool = false) throws {
        try AwseshValidation.startUrl(session.startUrl)
        try AwseshValidation.region(session.ssoRegion)
        try AwseshValidation.region(session.defaultRegion)
        let profile = profileName?.trimmingCharacters(in: .whitespaces) ?? ""
        // A name from before the rule may stay; only a new one is checked.
        if !profile.isEmpty, profile != sessionProfiles.profile(session: session.name) {
            try AwseshValidation.profileName(profile)
        }
        try store.saveSession(session, creating: creating)
        if let profileName { try sessionProfiles.setProfile(profileName, session: session.name) }
    }

    /// Remove a session along with its token and tracked credentials/profiles.
    public func removeSession(named name: String) throws {
        let session = try? store.session(named: name)
        try store.credentials.clearSession(name)
        if let session { try store.removeToken(startUrl: session.startUrl) }
        try store.removeSession(named: name)
        try sessionProfiles.setProfile(nil, session: name)
    }

    /// Remove a session's credentials and its token. The credentials go first:
    /// if that fails, the session stays signed in and the user can try again.
    public func signOut(session name: String) throws {
        let session = try requireSession(name)
        try store.credentials.clearSession(name)
        try store.removeToken(startUrl: session.startUrl)
        // A switch under way may have written more before the token was gone.
        try store.credentials.clearSession(name)
    }

    /// Unset the active credential without touching other sessions.
    public func clearActive() throws -> [CredentialInfo] {
        if let active = try activeCredential() { try clear(credential: active) }
        return try current()
    }

    /// Clear one live credential: stop tracking it and remove its profile from
    /// `~/.aws/credentials`. The same role stays live under other profiles.
    public func clear(credential: CredentialInfo) throws {
        try store.credentials.clear(profileName: credential.profileName, sessionName: credential.sessionName,
                                    accountId: credential.accountId, roleName: credential.roleName)
    }

    private func activeCredential() throws -> CredentialInfo? {
        try Self.activeCredential(in: current(), selection: currentSelection())
    }

    /// The one live credential to show as active: `[default]`, else what was
    /// activated last (an access set's first live member), else the newest.
    public static func activeCredential(in current: [CredentialInfo],
                                        selection: SelectionInfo?) -> CredentialInfo? {
        if let credential = current.first(where: \.isDefault) { return credential }
        let selected: CredentialInfo?
        switch selection {
        case .single(let credential): selected = credential
        case .accessSet(_, let live, _): selected = live.first
        case .profiles, nil: selected = nil
        }
        return current.first { $0 == selected } ?? current.last
    }

    /// The console URL for the active credential.
    public func consoleURL() throws -> URL {
        guard let active = try activeCredential() else { throw AwseshServiceError.nothingActive }
        return try consoleURL(for: active)
    }

    /// The console URL for a credential's account and role, or the portal's
    /// dashboard when the session has no valid token.
    public func consoleURL(for credential: CredentialInfo) throws -> URL {
        let session = try requireSession(credential.sessionName)
        let urlString: String
        if (try? store.token(startUrl: session.startUrl)) != nil {
            urlString = SSOService.accountURL(startUrl: session.startUrl,
                                              accountId: credential.accountId,
                                              roleName: credential.roleName)
        } else {
            urlString = SSOService.dashboardURL(startUrl: session.startUrl)
        }
        guard let url = URL(string: urlString) else { throw AwseshServiceError.nothingActive }
        return url
    }

    // MARK: - Preferences

    public func setStarred(_ value: Bool, session: String, accountId: String) throws {
        try starred.setStarred(value, session: session, accountId: accountId)
    }

    /// Persist the account-settings sheet in one change. Nil and roles left
    /// out stay as they are. An empty region clears the override; empty
    /// profile names clear the custom profile for that role.
    public func savePreferences(session: String, accountId: String, accountName: String,
                                defaultRole: String?, region: String?,
                                profileNamesByRole: [String: String]) throws {
        try store.savePreferences(
            sessionName: session, accountId: accountId, accountName: accountName,
            defaultRole: defaultRole, region: region?.trimmingCharacters(in: .whitespaces),
            profileNamesByRole: profileNamesByRole.mapValues { $0.trimmingCharacters(in: .whitespaces) })
    }

    // MARK: - Helpers

    func requireSession(_ name: String) throws -> SSOSession {
        guard let session = try store.session(named: name) else {
            throw AwseshServiceError.unknownSession(name)
        }
        return session
    }

    func requireToken(_ session: SSOSession) throws -> TokenCache {
        guard let token = try store.token(startUrl: session.startUrl) else {
            throw AwseshServiceError.notSignedIn(session.name)
        }
        return token
    }

    /// A session with the sign-in its requests are made under.
    struct SignIn: Sendable {
        let session: SSOSession
        let token: TokenCache
        let scope: String
    }

    func requireSignIn(_ sessionName: String) throws -> SignIn {
        let session = try requireSession(sessionName)
        let token = try requireToken(session)
        return SignIn(session: session, token: token, scope: token.roleScope(for: session))
    }

    func verify(_ signIn: SignIn) throws {
        guard try store.isCurrent(scope: signIn.scope, sessionName: signIn.session.name) else {
            throw AwseshServiceError.signInChanged(signIn.session.name)
        }
    }

    /// Run an AWS request. If AWS rejects the token even though it hadn't
    /// expired locally, drop it so the UI degrades to "Not signed in".
    func request<T>(_ signIn: SignIn,
                    _ body: (any SSOProviding) async throws -> T) async throws -> T {
        do {
            return try await body(providerFactory(signIn.session.ssoRegion))
        } catch where isTokenRejection(error) {
            try store.removeToken(rejected: signIn.token)
            throw AwseshServiceError.notSignedIn(signIn.session.name)
        }
    }

    /// Cached accounts, with roles only if they belong to this sign-in.
    func cachedAccounts(_ signIn: SignIn) throws -> [Account] {
        try store.accountCache(sessionName: signIn.session.name)?.scoped(to: signIn.scope).accounts ?? []
    }

    /// Cache a fresh account list. Accounts without roles in it keep the ones
    /// already loaded under the same sign-in.
    func saveAccounts(_ accounts: [Account], for signIn: SignIn) throws {
        let updated = try store.updateAccountCache(sessionName: signIn.session.name, scope: signIn.scope) { cache in
            let previous = cache?.scoped(to: signIn.scope)
            return AccountCache(accounts: accounts.map { account in
                guard !account.rolesLoaded, let known = previous?.account(account.accountId),
                      known.rolesLoaded else { return account }
                var account = account
                account.roles = known.roles
                account.rolesLoaded = true
                return account
            }, roleScope: signIn.scope)
        }
        if updated == nil { throw AwseshServiceError.signInChanged(signIn.session.name) }
    }

    func fetchRoles(accountId: String, for signIn: SignIn) async throws -> [String] {
        let roles = try await request(signIn) {
            try await $0.listRoles(token: signIn.token.token, accountId: accountId)
        }
        let updated = try store.updateAccountCache(sessionName: signIn.session.name, scope: signIn.scope) { cache in
            guard var cache = cache?.scoped(to: signIn.scope) else { throw AwseshStorageError.accountCacheMissing }
            cache.roleScope = signIn.scope
            for index in cache.accounts.indices where cache.accounts[index].accountId == accountId {
                cache.accounts[index].roles = roles
                cache.accounts[index].rolesLoaded = true
            }
            return cache
        }
        if updated == nil { throw AwseshServiceError.signInChanged(signIn.session.name) }
        return roles
    }

    /// Check a requested role, or choose one, fetching the account's roles
    /// when the cache can't answer.
    func resolveRole(_ requested: String?, account: Account, signIn: SignIn) async throws -> String {
        let preferred = try store.preferredRoles(sessionName: signIn.session.name)[account.accountId]
        func choose(from roles: [String]) -> String? {
            guard let requested else { return defaultRole(of: roles, preferred: preferred) }
            return roles.contains(requested) ? requested : nil
        }
        if account.rolesLoaded, let role = choose(from: account.roles) { return role }
        if let role = choose(from: try await fetchRoles(accountId: account.accountId, for: signIn)) { return role }
        throw requested.map { AwseshServiceError.roleUnavailable(role: $0, account: account.name) }
            ?? AwseshServiceError.noRole(account.name)
    }

    func preferredRegion(of accountId: String, signIn: SignIn) throws -> String {
        try store.preferredRegions(sessionName: signIn.session.name)[accountId].flatMap(nonEmpty)
            ?? signIn.session.defaultRegion
    }

    private func nonEmpty(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : trimmed
    }
}
