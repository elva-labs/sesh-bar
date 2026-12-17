import Foundation

/// One member of an access set, exactly as awsesh stores it.
struct ProfileBinding: Codable, Hashable, Sendable {
    let alias: String
    let sessionName: String
    let accountId: String
    let roleName: String

    func validate() throws {
        try AwseshValidation.accessSetAlias(alias)
        guard !AwseshValidation.trimmed(sessionName).isEmpty else {
            throw AccessSetError.invalidMember(alias: alias, reason: "requires an SSO session name")
        }
        guard AwseshValidation.accountId(accountId) else {
            throw AccessSetError.invalidMember(alias: alias, reason: "requires a 12-digit AWS account ID")
        }
        guard AwseshValidation.roleName(roleName) else {
            throw AccessSetError.invalidMember(alias: alias, reason: "requires a valid IAM role name")
        }
    }

    static func validate(_ bindings: [ProfileBinding], allowEmpty: Bool) throws {
        if bindings.isEmpty && !allowEmpty { throw AccessSetError.empty }
        try bindings.forEach { try $0.validate() }
        var aliases = Set<String>()
        for binding in bindings where !aliases.insert(binding.alias).inserted {
            throw AccessSetError.duplicateAlias(binding.alias)
        }
    }

    /// An account may appear once per set. Sets saved before that rule can
    /// still be edited, as long as the edit removes duplicates and leaves any
    /// remaining duplicate member unchanged.
    static func validateUniqueAccounts(_ bindings: [ProfileBinding], previous: [ProfileBinding]) throws {
        func duplicates(_ bindings: [ProfileBinding]) -> Int {
            bindings.count - Set(bindings.map(\.accountId)).count
        }
        var accounts = Set<String>()
        let repeated = bindings.map(\.accountId).filter { !accounts.insert($0).inserted }
        guard let accountId = repeated.first else { return }
        if duplicates(bindings) < duplicates(previous),
           bindings.allSatisfy({ !repeated.contains($0.accountId) || previous.contains($0) }) { return }
        throw AccessSetError.duplicateAccount(
            accountId: accountId, aliases: bindings.filter { $0.accountId == accountId }.map(\.alias))
    }
}

struct AccessSetDefinition: Codable, Hashable, Sendable {
    let name: String
    let profiles: [ProfileBinding]
}

public enum AccessSetError: LocalizedError, Equatable {
    case empty
    case invalidMember(alias: String, reason: String)
    case duplicateAlias(String)
    case duplicateAccount(accountId: String, aliases: [String])
    case invalidFile(String)
    case notFound(String)
    /// Edited or removed by another awsesh client since it was loaded.
    case changed(String)
    case alreadyExists(String)
    case renameIncomplete(original: String, replacement: String)
    case unknownSession(alias: String, session: String)
    case invalidSessionRegion(String)
    /// A member that couldn't be assumed, with the reason.
    case memberFailed(alias: String, session: String, accountId: String, role: String, reason: String)

    public var errorDescription: String? {
        switch self {
        case .empty: return "Add at least one profile to the access set"
        case .invalidMember(let alias, let reason): return "Profile \(alias) \(reason)"
        case .duplicateAlias(let alias): return "Duplicate profile: \(alias)"
        case .duplicateAccount(let accountId, let aliases):
            return "AWS account \(accountId) is used by several profiles: \(aliases.joined(separator: ", "))"
        case .invalidFile(let file): return "Invalid access set file: \(file)"
        case .notFound(let name): return "Access set not found: \(name)"
        case .changed(let name): return "Access set \(name) was changed in another client. Refresh and try again."
        case .alreadyExists(let name): return "An access set named \(name) already exists"
        case .renameIncomplete(let original, let replacement):
            return "Could not complete the rename. Both \(original) and \(replacement) may exist; refresh the list."
        case .unknownSession(let alias, let session): return "SSO session \(session) not found for profile \(alias)"
        case .invalidSessionRegion(let session): return "Invalid default region for SSO session \(session)"
        case .memberFailed(let alias, let session, let accountId, let role, let reason):
            return "Profile \(alias) (SSO session \(session), account \(accountId), role \(role)): \(reason)"
        }
    }
}

/// Access sets in `<configDir>/profile-groups/group-<name>.json`, shared with
/// the awsesh CLI and desktop app.
struct AccessSetStore: Sendable {
    let directory: String

    static func fileName(_ name: String) throws -> String {
        try AwseshValidation.accessSetName(name)
        return "group-\(name).json"
    }

    // MARK: - Reads

    func get(_ name: String) throws -> AccessSetDefinition? {
        try read(Self.fileName(name))
    }

    /// The files that look like access sets, in name order. Each is read
    /// separately so that a broken one doesn't hide the rest.
    func files() throws -> [String] {
        try Files.list(directory).filter { name in
            name.hasPrefix("group-") && name.hasSuffix(".json")
                && (try? Files.verifyRegularFile(Files.join(directory, name))) == true
        }.sorted()
    }

    func read(_ file: String) throws -> AccessSetDefinition? {
        guard let contents = try Files.readIfPresent(Files.join(directory, file)) else { return nil }
        guard let definition = try? AwseshJSON.decoder.decode(AccessSetDefinition.self, from: contents),
              try Self.fileName(definition.name) == file else {
            throw AccessSetError.invalidFile(file)
        }
        try ProfileBinding.validate(definition.profiles, allowEmpty: true)
        return definition
    }

    // MARK: - Writes

    /// Create a set, or replace an unchanged `original`, possibly under a new name.
    func save(_ definition: AccessSetDefinition, original: AccessSetDefinition?) throws {
        let target = Files.join(directory, try Self.fileName(definition.name))
        try ProfileBinding.validate(definition.profiles, allowEmpty: true)
        try locked {
            if let original { try checkUnchanged(original) }
            let existing = try get(definition.name)
            if existing != nil, original?.name != definition.name {
                throw AccessSetError.alreadyExists(definition.name)
            }
            try ProfileBinding.validateUniqueAccounts(definition.profiles, previous: existing?.profiles ?? [])
            try StagedFile(AwseshJSON.encode(definition) + Data("\n".utf8), beside: target).replace(target)
            guard let original, original.name != definition.name else { return }
            do {
                try Files.removeIfPresent(Files.join(directory, Self.fileName(original.name)))
            } catch {
                do { try Files.removeIfPresent(target) } catch {
                    throw AccessSetError.renameIncomplete(original: original.name, replacement: definition.name)
                }
                throw error
            }
        }
    }

    func remove(_ original: AccessSetDefinition) throws {
        let target = Files.join(directory, try Self.fileName(original.name))
        try locked {
            try checkUnchanged(original)
            try Files.removeIfPresent(target)
        }
    }

    private func checkUnchanged(_ original: AccessSetDefinition) throws {
        guard try get(original.name) == original else { throw AccessSetError.changed(original.name) }
    }

    private func locked(_ body: () throws -> Void) throws {
        // The directory may be a link: awsesh follows it.
        if try Files.canonicalize(directory) == nil { try Files.createDirectory(directory) }
        try Files.withLock(Files.join(directory, ".access-sets.lock"), body)
    }
}
