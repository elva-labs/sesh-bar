import AppKit
import AwseshCore
import SwiftUI

/// Login-flow state driving the device-code sheet.
struct LoginFlow: Identifiable {
    let id = UUID()
    let sessionName: String
    let info: SSOLoginInfo
}

/// A transient message in the popover. With `signIn` it offers a button that
/// starts that SSO session's sign-in, and stays up longer.
struct Notice: Identifiable, Equatable {
    let id = UUID()
    let message: String
    var signIn: String?
}

@MainActor
final class AppState: ObservableObject {
    let service: AwseshService

    @Published var sessions: [SessionInfo] = []
    @Published var accounts: [String: [AccountInfo]] = [:]
    @Published var current: [CredentialInfo] = []
    @Published var selection: SelectionInfo? = nil
    @Published var accessSets: [AccessSet] = []
    @Published var unreadableSets: [AccessSetList.Unreadable] = []
    @Published var isLoading = false
    @Published var switching: (session: String, accountId: String)? = nil
    @Published var assumingSet: String? = nil
    @Published var loginFlow: LoginFlow? = nil
    @Published var loginError: String? = nil
    @Published var notice: Notice? = nil
    @Published var search = "" { didSet { clampSelection() } }
    @Published var selectedEntryID: String? = nil
    /// Bumped when the popover opens so the view refocuses the search field.
    @Published var focusToken = 0
    @Published var accountSettingsTarget: Entry? = nil
    @Published var setPendingDelete: AccessSet? = nil
    /// Set by the popover's "Edit…"; Settings opens that set's editor.
    @Published var editSetRequest: String? = nil

    /// Fires when the active credential changes, so the tray can retitle.
    var onActiveChanged: (() -> Void)?

    private var loginTask: Task<Void, Never>?
    /// The last problem `reload()` reported, so the 60 s timer doesn't repeat it.
    private var lastReloadProblem: String?

    init(service: AwseshService = AwseshService()) {
        self.service = service
    }

    /// The credential the header shows: `[default]`, else the last one activated.
    var active: CredentialInfo? {
        AwseshService.activeCredential(in: current, selection: selection)
    }

    /// The access set that was assumed last and still has live profiles.
    var currentSet: AccessSet? { accessSets.first(where: \.isCurrent) }

    /// The tray title: the default account; with no default profile, the
    /// current access set, otherwise the account activated last.
    var trayTitle: String? {
        guard let active else { return nil }
        return active.isDefault ? active.accountName : currentSet?.name ?? active.accountName
    }

    /// Everything the entry is live as: `[default]` first, then the rest
    /// newest first. The same account can be live in several profiles.
    func credentials(for entry: Entry) -> [CredentialInfo] {
        let live = current.filter { $0.sessionName == entry.session.name && $0.accountId == entry.account.accountId }
        return live.filter(\.isDefault) + live.filter { !$0.isDefault }.reversed()
    }

    /// The active credential outlives its SSO session (issued STS creds are
    /// not revoked by sign-out) — true when that's the current situation.
    var activeSessionSignedOut: Bool {
        guard let active else { return false }
        return !(sessions.first { $0.name == active.sessionName }?.authenticated ?? false)
    }

    /// A switch or an assume is under way; the next one waits.
    var isBusy: Bool { switching != nil || assumingSet != nil }

    // MARK: - Visible items & keyboard selection

    /// Equality covers the contents, not just the ID: SwiftUI compares entries
    /// to decide whether a row has to pick up new roles or preferences.
    struct Entry: Identifiable, Equatable {
        let session: SessionInfo
        let account: AccountInfo
        var id: String { "\(session.name)|\(account.accountId)" }
    }

    /// A selectable row: an account or an access set.
    enum Item: Identifiable {
        case entry(Entry)
        case accessSet(AccessSet)

        var id: String {
            switch self {
            case .entry(let entry): return entry.id
            case .accessSet(let set): return AppState.itemID(set: set.name)
            }
        }
    }

    /// Entry IDs hold a `|`, which set names can't, so the two never collide.
    nonisolated static func itemID(set name: String) -> String { "set/\(name)" }

    private func matches(_ entry: Entry) -> Bool {
        searchMatches(search, in: accountSearchFields(session: entry.session.name, account: entry.account))
    }

    var starredEntries: [Entry] {
        sessions.filter(\.authenticated).flatMap { session in
            (accounts[session.name] ?? []).filter(\.starred)
                .map { Entry(session: session, account: $0) }
        }.filter(matches(_:))
    }

    /// Access sets matching the search, in the order awsesh lists them.
    var visibleSets: [AccessSet] {
        accessSets.filter { searchMatches(search, in: accessSetSearchFields(name: $0.name, members: $0.members)) }
    }

    func sessionEntries(_ session: SessionInfo) -> [Entry] {
        (accounts[session.name] ?? []).filter { !$0.starred }
            .map { Entry(session: session, account: $0) }
            .filter(matches(_:))
    }

    /// Everything currently visible, in display order. A signed-out session
    /// shows a sign-in row instead of its accounts.
    var visibleItems: [Item] {
        starredEntries.map(Item.entry) + visibleSets.map(Item.accessSet)
            + sessions.filter(\.authenticated).flatMap { sessionEntries($0) }.map(Item.entry)
    }

    private func clampSelection() {
        let visible = visibleItems
        if let selected = selectedEntryID, visible.contains(where: { $0.id == selected }) { return }
        selectedEntryID = visible.first?.id
    }

    func moveSelection(_ delta: Int) {
        selectedEntryID = movedSelection(in: visibleItems.map(\.id), from: selectedEntryID, by: delta)
            ?? selectedEntryID
    }

    /// ⌘1…⌘9 switch to the Nth visible starred account.
    func quickSelect(_ number: Int) {
        let starred = starredEntries
        guard let index = quickSelectIndex(number, count: starred.count) else { return }
        let entry = starred[index]
        switchTo(session: entry.session.name, account: entry.account, role: entry.account.defaultRole)
    }

    func activateSelection() {
        guard let selected = selectedEntryID,
              let item = visibleItems.first(where: { $0.id == selected }) else { return }
        switch item {
        case .entry(let entry):
            switchTo(session: entry.session.name, account: entry.account, role: entry.account.defaultRole)
        case .accessSet(let set):
            assume(set)
        }
    }

    func popoverOpened() {
        reload()
        search = ""
        selectedEntryID = visibleItems.first?.id
        focusToken += 1
    }

    // MARK: - Loading

    /// Reads every part on its own: one that fails keeps what it had and the
    /// rest still update. The first failure becomes the notice, once.
    func reload() {
        var firstError: Error?
        func attempt<T>(_ read: () throws -> T) -> T? {
            do { return try read() } catch {
                firstError = firstError ?? error
                return nil
            }
        }

        let loadedSessions = attempt { try service.sessions() }
        if let loadedSessions { sessions = loadedSessions }
        if let loadedCurrent = attempt({ try service.current() }) { current = loadedCurrent }
        if let loadedSelection = attempt({ try service.currentSelection() }) { selection = loadedSelection }

        let list = service.accessSets()
        accessSets = list.sets
        unreadableSets = list.unreadable

        var map = loadedSessions == nil ? accounts : [:]
        for session in loadedSessions ?? [] {
            if let loaded = attempt({ try service.accounts(session: session.name) }) {
                map[session.name] = loaded
            } else {
                map[session.name] = accounts[session.name] ?? []
            }
        }
        accounts = map
        clampSelection()
        onActiveChanged?()

        let problem = firstError?.localizedDescription
        if let problem, problem != lastReloadProblem { post(problem) }
        lastReloadProblem = problem
    }

    func refreshFromAWS() {
        isLoading = true
        Task {
            defer { isLoading = false }
            for session in sessions where session.authenticated {
                do {
                    accounts[session.name] = try await service.refreshAccounts(session: session.name)
                } catch {
                    report(error)
                }
            }
            reload()
        }
    }

    /// Fetch an account's roles unless they're loaded, and update the cache
    /// view. Throws for the caller to show next to what it's doing.
    @discardableResult
    func loadRoles(session: String, accountId: String) async throws -> AccountInfo {
        let info = try await service.loadRoles(session: session, accountId: accountId)
        accounts[session] = (accounts[session] ?? []).map { $0.accountId == accountId ? info : $0 }
        return info
    }

    /// The context menu's "Load roles".
    func loadRoles(for entry: Entry) {
        Task {
            do {
                let info = try await loadRoles(session: entry.session.name, accountId: entry.account.accountId)
                post("Loaded \(info.roles.count) role\(info.roles.count == 1 ? "" : "s") for \(entry.account.name)")
            } catch {
                report(error)
            }
        }
    }

    // MARK: - Actions

    func switchTo(session: String, account: AccountInfo, role: String?) {
        guard !isBusy else { return }
        switching = (session, account.accountId)
        Task {
            defer { switching = nil }
            do {
                // By ID, since names can repeat. Without a role the core
                // fetches the account's roles and picks one.
                post(try await service.setCredentials(
                    session: session, account: account.accountId,
                    role: role.flatMap { $0.isEmpty ? nil : $0 }))
            } catch {
                report(error)
            }
            reload()
        }
    }

    /// Assume every member of the set at once, each under its own profile.
    func assume(_ set: AccessSet) {
        guard !isBusy else { return }
        guard !set.members.isEmpty else {
            post("\(set.name) has no profiles yet. Add some with Edit….")
            return
        }
        assumingSet = set.name
        Task {
            defer { assumingSet = nil }
            do {
                post(try await service.assumeAccessSet(named: set.name))
            } catch {
                report(error)
            }
            reload()
        }
    }

    func toggleStar(session: String, account: AccountInfo) {
        do {
            try service.setStarred(!account.starred, session: session, accountId: account.accountId)
            reload()
        } catch {
            report(error)
        }
    }

    func clear(_ credential: CredentialInfo) {
        do {
            try service.clear(credential: credential)
        } catch {
            report(error)
        }
        reload()
    }

    func openConsole(for credential: CredentialInfo) {
        do {
            NSWorkspace.shared.open(try service.consoleURL(for: credential))
        } catch {
            report(error)
        }
    }

    func copyProfileExport(_ profile: String) {
        let command = exportCommand(profile: profile)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(command, forType: .string)
        post("Copied \(command)")
    }

    // MARK: - Access sets

    /// Saving and removing report to the Settings window that asks, which
    /// shows the error next to the input. The list reloads either way, since
    /// a failure can mean another client changed the set.
    func saveAccessSet(name: String, members: [AccessSetMember], original: AccessSet?) throws {
        defer { reload() }
        try service.saveAccessSet(name: name, members: members, original: original)
    }

    func removeAccessSet(_ set: AccessSet) throws {
        defer { reload() }
        try service.removeAccessSet(set)
    }

    /// The popover's confirmed delete.
    func deletePendingSet() {
        guard let set = setPendingDelete else { return }
        setPendingDelete = nil
        do {
            try removeAccessSet(set)
            post("Deleted \(set.name)")
        } catch {
            report(error)
        }
    }

    // MARK: - Sign in / out

    func signIn(session name: String) {
        loginError = nil
        Task {
            do {
                let info = try await service.startLogin(session: name)
                loginFlow = LoginFlow(sessionName: name, info: info)
                if let url = URL(string: info.verificationUriComplete) {
                    NSWorkspace.shared.open(url)
                }
                loginTask = Task {
                    do {
                        try await service.awaitToken(session: name, login: info)
                        self.loginFlow = nil
                        self.reload()
                        self.refreshFromAWS()
                    } catch is CancellationError {
                        // user cancelled the sheet
                    } catch {
                        self.loginError = error.localizedDescription
                    }
                }
            } catch {
                report(error)
            }
        }
    }

    func cancelLogin() {
        loginTask?.cancel()
        loginTask = nil
        loginFlow = nil
    }

    func signOut(session name: String) {
        do {
            try service.signOut(session: name)
        } catch {
            report(error)
        }
        reload() // also after a failure: part of it may be done
    }

    // MARK: - Session management

    func saveSession(_ session: SSOSession, profileName: String, creating: Bool) throws {
        defer { reload() }
        try service.saveSession(session, profileName: profileName, creating: creating)
    }

    func removeSession(named name: String) throws {
        defer { reload() }
        try service.removeSession(named: name)
    }

    /// Throws for the card to show; on success closes it.
    func saveAccountSettings(entry: Entry, defaultRole: String?, region: String?,
                             profileNamesByRole: [String: String]) throws {
        try service.savePreferences(session: entry.session.name,
                                    accountId: entry.account.accountId,
                                    accountName: entry.account.name,
                                    defaultRole: defaultRole, region: region,
                                    profileNamesByRole: profileNamesByRole)
        accountSettingsTarget = nil
        post("Saved settings for \(entry.account.name)")
        reload()
    }

    // MARK: - Notices

    func post(_ message: String, signIn session: String? = nil) {
        notice = Notice(message: message, signIn: session)
    }

    /// Show an error; a signed-out session gets a way to sign in. Nothing
    /// starts until the user clicks it.
    private func report(_ error: Error) {
        if case AwseshServiceError.notSignedIn(let name) = error {
            post("Signed out of \(name).", signIn: name)
        } else {
            post(error.localizedDescription)
        }
    }
}
