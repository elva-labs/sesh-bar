import AwseshCore
import SwiftUI

/// What the Settings window's access-set sheet edits.
struct SetEditTarget: Identifiable {
    /// The set as it was loaded, which the save is checked against. Nil for a new one.
    let original: AccessSet?
    var id: String { original?.name ?? "new" }
}

/// Name and members of an access set. A member is picked from the cached
/// accounts: SSO session, then account, then role.
struct AccessSetForm: View {
    @ObservedObject var state: AppState
    let original: AccessSet?
    let onClose: () -> Void

    /// A member being edited. Saved members keep their values even when the
    /// session, account or role is gone from the cache.
    struct Draft: Identifiable {
        let id = UUID()
        var alias = ""
        /// Until the user types in it, the alias follows the suggested name.
        var aliasEdited = false
        var session = ""
        var accountId = ""
        /// As saved, for when the cache doesn't have the account.
        var accountName: String?
        var role = ""
    }

    enum RoleLoad: Equatable {
        case loading
        case failed(String)
    }

    @State private var name: String
    @State private var drafts: [Draft]
    /// By "session|accountId".
    @State private var roleLoads: [String: RoleLoad] = [:]
    @State private var saveError: String?

    init(state: AppState, original: AccessSet?, onClose: @escaping () -> Void) {
        self.state = state
        self.original = original
        self.onClose = onClose
        _name = State(initialValue: original?.name ?? "")
        _drafts = State(initialValue: (original?.members ?? []).map {
            Draft(alias: $0.alias, aliasEdited: true, session: $0.sessionName,
                  accountId: $0.accountId, accountName: $0.accountName, role: $0.roleName)
        })
    }

    // MARK: - Lookups

    private func cachedAccounts(_ session: String) -> [AccountInfo] { state.accounts[session] ?? [] }

    private func account(of draft: Draft) -> AccountInfo? {
        cachedAccounts(draft.session).first { $0.accountId == draft.accountId }
    }

    private func isSignedIn(_ session: String) -> Bool {
        state.sessions.first { $0.name == session }?.authenticated ?? false
    }

    private func loadKey(_ session: String, _ accountId: String) -> String { "\(session)|\(accountId)" }

    private func draft(_ id: UUID) -> Draft? { drafts.first { $0.id == id } }

    private func update(_ id: UUID, _ change: (inout Draft) -> Void) {
        guard let index = drafts.firstIndex(where: { $0.id == id }) else { return }
        change(&drafts[index])
    }

    /// The session's accounts, minus those other members already use: an
    /// account may appear only once in a set.
    private func accountOptions(for draft: Draft) -> [AccountInfo] {
        let usedElsewhere = Set(drafts.filter { $0.id != draft.id }.map(\.accountId))
        return cachedAccounts(draft.session)
            .filter { !usedElsewhere.contains($0.accountId) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private func roleOptions(for draft: Draft) -> [String] {
        var roles = (account(of: draft)?.roles ?? []).sorted { roleRank($0) < roleRank($1) }
        if !draft.role.isEmpty, !roles.contains(draft.role) { roles.append(draft.role) }
        return roles
    }

    // MARK: - Validation (the core's rules, shown next to the field)

    private var nameProblem: String? {
        guard !name.isEmpty else { return nil }
        do { try AwseshValidation.accessSetName(name) } catch { return error.localizedDescription }
        return nil
    }

    private func aliasProblem(_ draft: Draft) -> String? {
        guard !draft.alias.isEmpty else { return nil }
        do { try AwseshValidation.accessSetAlias(draft.alias) } catch { return error.localizedDescription }
        if drafts.contains(where: { $0.id != draft.id && $0.alias == draft.alias }) {
            return "Another profile in this set has this name"
        }
        return nil
    }

    private func isComplete(_ draft: Draft) -> Bool {
        !draft.alias.isEmpty && !draft.session.isEmpty && !draft.accountId.isEmpty && !draft.role.isEmpty
    }

    private var canSave: Bool {
        (try? AwseshValidation.accessSetName(name)) != nil
            && drafts.allSatisfy { isComplete($0) && aliasProblem($0) == nil }
    }

    // MARK: - Changes

    private func setSession(_ id: UUID, _ session: String) {
        update(id) { draft in
            guard draft.session != session else { return }
            draft.session = session
            if !cachedAccounts(session).contains(where: { $0.accountId == draft.accountId }) {
                draft.accountId = ""
                draft.accountName = nil
                draft.role = ""
            }
        }
    }

    // Choosing a menu's current item again also calls its setter; that must
    // not reset the rest of the member.

    private func setAccount(_ id: UUID, _ accountId: String) {
        guard draft(id)?.accountId != accountId else { return }
        update(id) { draft in
            draft.accountId = accountId
            let account = cachedAccounts(draft.session).first { $0.accountId == accountId }
            draft.accountName = account?.name
            draft.role = account.flatMap { $0.rolesLoaded ? $0.defaultRole : nil } ?? ""
        }
        suggestAlias(id)
        if let draft = draft(id) { loadRolesIfNeeded(draft) }
    }

    private func setRole(_ id: UUID, _ role: String) {
        guard draft(id)?.role != role else { return }
        update(id) { $0.role = role }
        suggestAlias(id)
    }

    private func suggestAlias(_ id: UUID) {
        guard let draft = draft(id), !draft.aliasEdited, !draft.accountId.isEmpty, !draft.role.isEmpty else { return }
        let suggestion = suggestedProfileName(accountName: draft.accountName ?? "",
                                              accountId: draft.accountId, role: draft.role)
        update(id) { $0.alias = suggestion }
    }

    private func loadRolesIfNeeded(_ draft: Draft) {
        guard let account = account(of: draft), !account.rolesLoaded, isSignedIn(draft.session) else { return }
        loadRoles(session: draft.session, accountId: draft.accountId)
    }

    private func loadRoles(session: String, accountId: String) {
        let key = loadKey(session, accountId)
        guard roleLoads[key] != .loading else { return }
        roleLoads[key] = .loading
        Task {
            do {
                let info = try await state.loadRoles(session: session, accountId: accountId)
                roleLoads[key] = nil
                // Members that were waiting for a role take the default one.
                for waiting in drafts where waiting.session == session && waiting.accountId == accountId
                    && waiting.role.isEmpty {
                    setRole(waiting.id, info.defaultRole ?? "")
                }
            } catch {
                roleLoads[key] = .failed(error.localizedDescription)
            }
        }
    }

    private func addMember() {
        let session = drafts.last?.session ?? state.sessions.first?.name ?? ""
        drafts.append(Draft(session: session))
    }

    private func save() {
        let members = drafts.map {
            AccessSetMember(alias: $0.alias, sessionName: $0.session, accountId: $0.accountId,
                            accountName: $0.accountName, roleName: $0.role)
        }
        do {
            try state.saveAccessSet(name: name, members: members, original: original)
            onClose()
        } catch {
            // The sheet and what's typed in it stay; the list behind it has reloaded.
            var message = error.localizedDescription
            if case AccessSetError.changed = error {
                message += " Close this editor and open the set again to continue from its latest version."
            }
            saveError = message
        }
    }

    // MARK: - Views

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(original == nil ? "Add access set" : "Edit \(original!.name)").font(.headline)

            VStack(alignment: .leading, spacing: 3) {
                Text("NAME").settingsLabel()
                TextField("", text: $name, prompt: Text("e.g. platform-prod"))
                    .textFieldStyle(.roundedBorder)
                if let nameProblem { problemText(nameProblem) }
            }

            HStack {
                Text("PROFILES").settingsLabel()
                Spacer()
                Button { addMember() } label: { Label("Add profile", systemImage: "plus") }
                    .controlSize(.small)
            }
            if drafts.isEmpty {
                Text("No profiles yet. An empty set can be saved, but not assumed.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                ContentSizedScroll(maxHeight: 330) {
                    VStack(spacing: 8) {
                        ForEach(drafts) { memberRow($0) }
                    }
                }
            }

            Text("Assuming a set writes every profile to ~/.aws/credentials at once and leaves [default] alone. An account can appear once per set.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let saveError { problemText(saveError) }

            HStack {
                Spacer()
                Button("Cancel", action: onClose).keyboardShortcut(.cancelAction)
                Button("Save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
            }
        }
        .padding(16)
        .frame(width: 460)
        .sheet(item: $state.loginFlow) { flow in
            LoginSheet(state: state, flow: flow)
        }
        .task {
            for draft in drafts { loadRolesIfNeeded(draft) }
        }
    }

    private func memberRow(_ draft: Draft) -> some View {
        HStack(alignment: .top, spacing: 6) {
            VStack(alignment: .leading, spacing: 5) {
                field("Session") { sessionPicker(draft) }
                if !draft.session.isEmpty, !isSignedIn(draft.session) {
                    HStack(spacing: 6) {
                        Text("Signed out of \(draft.session): roles can't be loaded.")
                            .font(.system(size: 10)).foregroundStyle(.orange)
                        Button("Sign in…") { state.signIn(session: draft.session) }
                            .controlSize(.mini)
                    }
                }
                field("Account") { accountPicker(draft) }
                field("Role") { rolePicker(draft) }
                field("Profile") {
                    VStack(alignment: .leading, spacing: 2) {
                        TextField("", text: Binding(
                            get: { draft.alias },
                            set: { value in
                                // Gaining or losing focus sets the same text again.
                                guard value != draft.alias else { return }
                                update(draft.id) { $0.alias = value; $0.aliasEdited = !value.isEmpty }
                            }))
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11).monospaced())
                        if let problem = aliasProblem(draft) { problemText(problem) }
                    }
                }
            }
            Button {
                drafts.removeAll { $0.id == draft.id }
            } label: { Image(systemName: "trash") }
                .buttonStyle(.borderless)
                .accessibilityLabel("Remove profile \(draft.alias)")
        }
        .controlSize(.small)
        .padding(8)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
    }

    private func field<Content: View>(_ label: String, @ViewBuilder _ content: () -> Content) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(label).font(.system(size: 11)).foregroundStyle(.secondary)
                .frame(width: 50, alignment: .leading)
            content()
        }
    }

    private func sessionPicker(_ draft: Draft) -> some View {
        Picker("", selection: Binding(get: { draft.session }, set: { setSession(draft.id, $0) })) {
            if draft.session.isEmpty { Text("Choose session…").tag("") }
            ForEach(state.sessions, id: \.name) { Text($0.name).tag($0.name) }
            if !draft.session.isEmpty, !state.sessions.contains(where: { $0.name == draft.session }) {
                Text("\(draft.session) (removed)").tag(draft.session)
            }
        }
        .labelsHidden()
    }

    private func accountPicker(_ draft: Draft) -> some View {
        let options = accountOptions(for: draft)
        return Picker("", selection: Binding(get: { draft.accountId }, set: { setAccount(draft.id, $0) })) {
            if draft.accountId.isEmpty { Text("Choose account…").tag("") }
            ForEach(options) { Text("\($0.name) (\($0.accountId))").tag($0.accountId) }
            // A saved account the cache no longer lists, or only lists for another member.
            if !draft.accountId.isEmpty, !options.contains(where: { $0.accountId == draft.accountId }) {
                let known = account(of: draft) != nil
                let label = draft.accountName.map { "\($0) (\(draft.accountId))" } ?? draft.accountId
                Text(label + (known ? "" : " — not in cache"))
                    .tag(draft.accountId)
            }
        }
        .labelsHidden()
        .disabled(draft.session.isEmpty)
    }

    private func rolePicker(_ draft: Draft) -> some View {
        let account = account(of: draft)
        let load = account.flatMap { roleLoads[loadKey(draft.session, $0.accountId)] }
        return HStack(spacing: 6) {
            Picker("", selection: Binding(get: { draft.role }, set: { setRole(draft.id, $0) })) {
                if draft.role.isEmpty { Text("Choose role…").tag("") }
                ForEach(roleOptions(for: draft), id: \.self) { role in
                    let missing = account?.rolesLoaded == true && !(account?.roles.contains(role) ?? false)
                    Text(shortRole(role) + (missing ? " — not available" : "")).tag(role)
                }
            }
            .labelsHidden()
            .disabled(draft.accountId.isEmpty)
            if load == .loading {
                ProgressView().controlSize(.small)
            } else if case .failed(let message)? = load {
                Text(message).font(.system(size: 10)).foregroundStyle(.red).lineLimit(2)
                    .help(message)
                Button("Retry") { loadRoles(session: draft.session, accountId: draft.accountId) }
                    .controlSize(.mini)
            } else if let account, !account.rolesLoaded, isSignedIn(draft.session) {
                Button("Load roles") { loadRoles(session: draft.session, accountId: account.accountId) }
                    .controlSize(.mini)
            }
        }
    }

    private func problemText(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10)).foregroundStyle(.red)
            .fixedSize(horizontal: false, vertical: true)
    }
}
