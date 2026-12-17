import AwseshCore
import KeyboardShortcuts
import SwiftUI

struct SettingsView: View {
    @ObservedObject var state: AppState

    @State private var editing: EditTarget? = nil
    @State private var confirmRemove: String? = nil
    @State private var editingSet: SetEditTarget? = nil
    @State private var confirmRemoveSet: AccessSet? = nil
    @State private var removeError: String? = nil

    struct EditTarget: Identifiable {
        var id: String { original ?? "new" }
        var original: String?
        var name = ""
        var startUrl = ""
        var ssoRegion = "us-east-1"
        var defaultRegion = "us-east-1"
        var profileName = ""
        /// The profile as loaded, which stays valid as it is.
        var originalProfileName = ""
    }

    var body: some View {
        Form {
            Section("General") {
                KeyboardShortcuts.Recorder("Open sesh-bar:", name: .togglePopover)
            }
            Section("SSO sessions") {
                if state.sessions.isEmpty {
                    Text("No sessions yet.").foregroundStyle(.secondary)
                }
                ForEach(state.sessions, id: \.name) { session in
                    HStack {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(session.name)
                            Text(session.startUrl).font(.caption).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle)
                            Text("Profile: \(session.profileName)").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if session.authenticated {
                            Text("Signed in").font(.caption).foregroundStyle(.green)
                            Button("Sign out") { state.signOut(session: session.name) }
                                .controlSize(.small)
                        } else {
                            Button("Sign in…") { state.signIn(session: session.name) }
                                .controlSize(.small)
                        }
                        Button {
                            let profile = session.profileName == "default" ? "" : session.profileName
                            editing = EditTarget(original: session.name, name: session.name,
                                                 startUrl: session.startUrl,
                                                 ssoRegion: session.ssoRegion,
                                                 defaultRegion: session.defaultRegion,
                                                 profileName: profile, originalProfileName: profile)
                        } label: { Image(systemName: "pencil") }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Edit \(session.name)")
                        Button(role: .destructive) {
                            confirmRemove = session.name
                        } label: { Image(systemName: "trash") }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Remove \(session.name)")
                    }
                }
                Button("Add session…") { editing = EditTarget(original: nil) }
            }
            Section("Access sets") {
                if state.accessSets.isEmpty && state.unreadableSets.isEmpty {
                    Text("No access sets yet.").foregroundStyle(.secondary)
                }
                ForEach(state.accessSets) { set in
                    HStack {
                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 6) {
                                Text(set.name)
                                if set.isCurrent {
                                    Text(set.activeLabel).font(.caption).foregroundStyle(set.activeTint)
                                }
                            }
                            Text(set.members.isEmpty ? "Empty" : set.members.map(\.alias).joined(separator: ", "))
                                .font(.caption).foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        Spacer()
                        Button {
                            editingSet = SetEditTarget(original: set)
                        } label: { Image(systemName: "pencil") }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Edit \(set.name)")
                        Button(role: .destructive) {
                            confirmRemoveSet = set
                        } label: { Image(systemName: "trash") }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Delete \(set.name)")
                    }
                }
                ForEach(state.unreadableSets, id: \.file) { unreadable in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(unreadable.file).font(.caption.monospaced())
                        Text(unreadable.message).font(.caption).foregroundStyle(.orange)
                    }
                }
                Button("Add access set…") { editingSet = SetEditTarget(original: nil) }
                Text("Assuming a set writes each of its profiles to ~/.aws/credentials at once, leaving [default] alone. Sets are shared with the awsesh CLI.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let removeError {
                Text(removeError).font(.caption).foregroundStyle(.red)
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 480, idealWidth: 520, minHeight: 380, idealHeight: 560)
        .sheet(item: $editing) { target in
            SessionForm(state: state, target: target) { editing = nil }
        }
        .sheet(item: $editingSet) { target in
            AccessSetForm(state: state, original: target.original) { editingSet = nil }
        }
        // The login sheet belongs to whichever sheet is open, if any: only
        // one can be presented from here at a time.
        .sheet(item: Binding(
            get: { editing == nil && editingSet == nil ? state.loginFlow : nil },
            set: { if editing == nil && editingSet == nil { state.loginFlow = $0 } })) { flow in
            LoginSheet(state: state, flow: flow)
        }
        .confirmationDialog("Remove session \"\(confirmRemove ?? "")\"?",
                            isPresented: .init(get: { confirmRemove != nil },
                                               set: { if !$0 { confirmRemove = nil } })) {
            Button("Remove and clear its credentials", role: .destructive) {
                if let name = confirmRemove { attempt { try state.removeSession(named: name) } }
                confirmRemove = nil
            }
        } message: {
            Text("Also signs out and removes its profiles from ~/.aws/credentials.")
        }
        .confirmationDialog("Delete access set \"\(confirmRemoveSet?.name ?? "")\"?",
                            isPresented: .init(get: { confirmRemoveSet != nil },
                                               set: { if !$0 { confirmRemoveSet = nil } })) {
            Button("Delete", role: .destructive) {
                if let set = confirmRemoveSet { attempt { try state.removeAccessSet(set) } }
                confirmRemoveSet = nil
            }
        } message: {
            Text("Removes the set only. Profiles it already wrote to ~/.aws/credentials stay.")
        }
        .onAppear(perform: openRequestedSet)
        .onChange(of: state.editSetRequest) { _ in openRequestedSet() }
    }

    private func attempt(_ action: () throws -> Void) {
        do {
            try action()
            removeError = nil
        } catch {
            removeError = error.localizedDescription
        }
    }

    /// The popover's "Edit…" on a set: open that set's editor.
    private func openRequestedSet() {
        guard let name = state.editSetRequest else { return }
        state.editSetRequest = nil
        guard editing == nil, editingSet == nil,
              let set = state.accessSets.first(where: { $0.name == name }) else { return }
        editingSet = SetEditTarget(original: set)
    }
}

struct SessionForm: View {
    @ObservedObject var state: AppState
    @State var target: SettingsView.EditTarget
    let onClose: () -> Void

    @State private var saveError: String?

    // The core's rules, shown under the form. Empty fields only disable
    // Save: nothing to complain about yet.

    private func problem(_ value: String, _ check: (String) throws -> Void) -> String? {
        guard !value.isEmpty else { return nil }
        do { try check(value) } catch { return error.localizedDescription }
        return nil
    }

    private var problems: [String] {
        let profile = target.profileName.trimmingCharacters(in: .whitespaces)
        return [
            problem(target.startUrl, AwseshValidation.startUrl),
            problem(target.ssoRegion, AwseshValidation.region),
            problem(target.defaultRegion, AwseshValidation.region),
            // A name saved before the rule stays valid as it is.
            profile == target.originalProfileName ? nil : problem(profile, AwseshValidation.profileName),
        ].compactMap { $0 }
    }

    private var valid: Bool {
        (try? AwseshValidation.sessionName(target.name)) != nil
            && !target.startUrl.isEmpty && !target.ssoRegion.isEmpty && !target.defaultRegion.isEmpty
            && problems.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(target.original == nil ? "Add SSO session" : "Edit \(target.original!)")
                .font(.headline)
            Form {
                TextField("Name", text: $target.name)
                    .disabled(target.original != nil) // name is the storage key
                TextField("Start URL", text: $target.startUrl, prompt: Text("https://…awsapps.com/start"))
                TextField("SSO region", text: $target.ssoRegion)
                TextField("Default region", text: $target.defaultRegion)
                TextField("CLI profile", text: $target.profileName, prompt: Text("default"))
            }
            Text("Switches write to this profile in ~/.aws/credentials. Give sessions different profiles to keep them active side by side, then pick one with AWS_PROFILE=name. A role's own profile name (account settings) wins over this.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(problems + [saveError].compactMap { $0 }, id: \.self) { message in
                Text(message).font(.caption).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel", action: onClose).keyboardShortcut(.cancelAction)
                Button("Save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!valid)
            }
        }
        .padding(16)
        .frame(width: 380)
    }

    /// Closes only when it worked; otherwise the error shows here.
    private func save() {
        do {
            try state.saveSession(SSOSession(name: target.name,
                                             startUrl: target.startUrl,
                                             ssoRegion: target.ssoRegion,
                                             defaultRegion: target.defaultRegion),
                                  profileName: target.profileName, creating: target.original == nil)
            onClose()
        } catch {
            saveError = error.localizedDescription
        }
    }
}
