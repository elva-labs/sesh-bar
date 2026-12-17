import Foundation

/// The contents of `storage/credentials/active.json`: every credential awsesh
/// tracks, and which activation is the current one. Expired entries stay in
/// the file until something replaces them and are filtered when read.
struct CredentialState {
    var active: [TrackedCredential]
    var selection: Selection?
    private var raw: JSONObject = [:]

    enum Selection {
        case single(activationId: String, credential: LastSetCredential)
        case accessSet(activationId: String, name: String, setAt: String, profiles: [ActiveCredential])
        case profiles
        /// Written by a newer awsesh; kept until the next activation.
        case unknown(JSONValue)
    }

    struct TrackedCredential {
        var credential: ActiveCredential
        /// Links the credential to the selection it was activated by.
        var activationId: String?
        private var raw: JSONObject = [:]

        init(credential: ActiveCredential, activationId: String?) {
            self.credential = credential
            self.activationId = activationId
        }

        init(json: JSONValue) throws {
            raw = try json.requireObject()
            credential = try raw.decoded(as: ActiveCredential.self)
            activationId = raw["activationId"]?.string
        }

        func json() throws -> JSONValue {
            var fields = raw.overlaid(with: try JSONObject(encoding: credential))
            if let activationId { fields["activationId"] = .string(activationId) }
            return .object(fields)
        }
    }

    init(active: [TrackedCredential], selection: Selection?) {
        self.active = active
        self.selection = selection
    }

    // MARK: - Transitions

    /// Make these credentials the current activation. A profile holds one
    /// credential, so whatever was tracked under the same names goes; the same
    /// account and role may stay live under other names.
    mutating func activate(_ credentials: [ActiveCredential], as selection: (_ activationId: String) -> Selection) {
        let activationId = UUID().uuidString.lowercased()
        let names = Set(credentials.map(\.profileName))
        active.removeAll { names.contains($0.credential.profileName) }
        active += credentials.map { TrackedCredential(credential: $0, activationId: activationId) }
        self.selection = selection(activationId)
    }

    /// Point the selection at an already tracked credential, if it's still live.
    mutating func selectSingle(_ credential: LastSetCredential, activationId: String, now: Date) {
        guard let index = active.firstIndex(where: {
            $0.credential.profileName == credential.profileName
                && $0.credential.sessionName == credential.sessionName
                && $0.credential.accountId == credential.accountId
                && $0.credential.roleName == credential.roleName
                && $0.credential.isActive(at: now)
        }) else { return }
        active[index].activationId = activationId
        selection = .single(activationId: activationId, credential: credential)
    }

    // MARK: - Queries

    func activeCredentials(now: Date) -> [ActiveCredential] {
        active.map(\.credential).filter { $0.isActive(at: now) }
    }

    /// The current selection, or nil once none of its credentials are live.
    func currentSelection(now: Date) -> CurrentCredentialSelection? {
        func live(_ activationId: String) -> [ActiveCredential] {
            active.filter { $0.activationId == activationId }.map(\.credential)
                .filter { $0.isActive(at: now) }
        }
        switch selection {
        case .single(let activationId, _):
            return live(activationId).first.map(CurrentCredentialSelection.single)
        case .accessSet(let activationId, let name, let setAt, let profiles):
            let live = live(activationId)
            return live.isEmpty ? nil : .accessSet(name: name, setAt: setAt, members: profiles, live: live)
        case .profiles:
            let live = activeCredentials(now: now)
            return live.isEmpty ? nil : .profiles(live)
        case .unknown, nil:
            return nil
        }
    }
}

/// What the user activated last, as far as it's still live.
public enum CurrentCredentialSelection: Hashable, Sendable {
    /// One account and role.
    case single(ActiveCredential)
    /// An access set: the members it was assumed with, and those still live.
    case accessSet(name: String, setAt: String, members: [ActiveCredential], live: [ActiveCredential])
    /// Independent profiles with no single current one.
    case profiles([ActiveCredential])
}

// MARK: - JSON

private struct InvalidState: Error {}

private extension JSONValue {
    func requireObject() throws -> JSONObject {
        guard let object else { throw InvalidState() }
        return object
    }

    func requireArray() throws -> [JSONValue] {
        guard case .array(let values) = self else { throw InvalidState() }
        return values
    }
}

private extension JSONObject {
    func requireString(_ key: String) throws -> String {
        guard let value = self[key]?.string else { throw InvalidState() }
        return value
    }
}

extension CredentialState {
    static func decode(_ contents: Data, path: String, legacySelection: () throws -> LastSetCredential?,
                       now: Date) throws -> CredentialState {
        do {
            let json = try AwseshJSON.decoder.decode(JSONValue.self, from: contents)
            switch json {
            case .object(let object): return try CredentialState(object)
            case .array(let entries):
                return legacy(try entries.map(TrackedCredential.init(json:)),
                              last: try legacySelection(), now: now)
            case .null: return legacy([], last: try legacySelection(), now: now)
            default: throw InvalidState()
            }
        } catch let error as AwseshStorageError {
            throw error
        } catch {
            throw AwseshStorageError.invalidJSON(path: path)
        }
    }

    /// Before 1.6, awsesh kept a bare array here and the last activation in
    /// `last-set.json`. The selection gets an ID derived from that file, so
    /// it's the same on every read until the first write migrates it.
    static func legacy(_ active: [TrackedCredential], last: LastSetCredential?, now: Date) -> CredentialState {
        var state = CredentialState(active: active, selection: .profiles)
        if let last { state.selectSingle(last, activationId: "legacy:\(last.setAt)", now: now) }
        return state
    }

    private init(_ object: JSONObject) throws {
        guard let entries = object["active"] else { throw InvalidState() }
        active = try entries.requireArray().map(TrackedCredential.init(json:))
        raw = object
        switch object["selection"] {
        case nil, .null: selection = nil
        case .some(let value): selection = try Selection(value)
        }
    }

    func encoded() throws -> Data {
        var object = raw
        object["active"] = .array(try active.map { try $0.json() })
        object["selection"] = try selection?.json() ?? .null
        return try AwseshJSON.encode(object)
    }
}

private extension CredentialState.Selection {
    init(_ json: JSONValue) throws {
        let fields = try json.requireObject()
        switch try fields.requireString("kind") {
        case "single":
            self = .single(activationId: try fields.requireString("activationId"),
                           credential: try (fields["credential"] ?? .null).requireObject()
                               .decoded(as: LastSetCredential.self))
        case "access-set":
            self = .accessSet(activationId: try fields.requireString("activationId"),
                              name: try fields.requireString("name"),
                              setAt: try fields.requireString("setAt"),
                              profiles: try (fields["profiles"] ?? .null).requireArray()
                                  .map { try $0.requireObject().decoded(as: ActiveCredential.self) })
        case "profiles": self = .profiles
        default: self = .unknown(json)
        }
    }

    func json() throws -> JSONValue {
        switch self {
        case .single(let activationId, let credential):
            return .object(["kind": .string("single"), "activationId": .string(activationId),
                            "credential": .object(try JSONObject(encoding: credential))])
        case .accessSet(let activationId, let name, let setAt, let profiles):
            return .object(["kind": .string("access-set"), "activationId": .string(activationId),
                            "name": .string(name), "setAt": .string(setAt),
                            "profiles": .array(try profiles.map { .object(try JSONObject(encoding: $0)) })])
        case .profiles: return .object(["kind": .string("profiles")])
        case .unknown(let json): return json
        }
    }
}
