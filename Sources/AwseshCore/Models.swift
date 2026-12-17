import Foundation

/// Timestamps as awsesh writes them: RFC 3339 in UTC with milliseconds, the
/// same text as JavaScript's `Date.toISOString()`.
enum AwseshTime {
    private static let formatter = ISO8601DateFormatter()

    /// Whole milliseconds since the epoch. `Date` can't represent every
    /// millisecond exactly, so absorb its sub-microsecond error before flooring.
    static func milliseconds(_ date: Date) -> Int64 {
        Int64(((date.timeIntervalSince1970 * 1_000_000).rounded() / 1000).rounded(.down))
    }

    static func string(_ date: Date) -> String {
        let milliseconds = milliseconds(date)
        let seconds = Int64((Double(milliseconds) / 1000).rounded(.down))
        let base = formatter.string(from: Date(timeIntervalSince1970: TimeInterval(seconds)))
        return base.dropLast() + String(format: ".%03dZ", Int(milliseconds - seconds * 1000))
    }

    /// Accepts any number of fractional digits; the formatter alone doesn't.
    static func date(_ string: String) -> Date? {
        var whole = string
        var fraction = 0.0
        if let range = string.range(of: #"\.[0-9]+"#, options: .regularExpression) {
            fraction = Double("0" + string[range]) ?? 0
            whole.removeSubrange(range)
        }
        return formatter.date(from: whole)?.addingTimeInterval(fraction)
    }

    /// Same comparison as awsesh: an unreadable expiration counts as expired.
    static func isActive(expiration: String, now: Date) -> Bool {
        guard let date = date(expiration) else { return false }
        return milliseconds(date) > milliseconds(now)
    }
}

/// JSON en/decoding matched to awsesh, so files written by either parse in the other.
enum AwseshJSON {
    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .custom { decoder in
            let s = try decoder.singleValueContainer().decode(String.self)
            if let date = AwseshTime.date(s) { return date }
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "Unparseable ISO 8601 date: \(s)"))
        }
        return d
    }()

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        e.dateEncodingStrategy = .custom { date, encoder in
            var c = encoder.singleValueContainer()
            try c.encode(AwseshTime.string(date))
        }
        return e
    }()

    static func encode(_ value: some Encodable) throws -> Data { try encoder.encode(value) }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data, path: String) throws -> T {
        do {
            return try decoder.decode(type, from: data)
        } catch is DecodingError {
            throw AwseshStorageError.invalidJSON(path: path)
        }
    }
}

public struct SSOSession: Codable, Hashable, Sendable {
    public var name: String
    public var startUrl: String
    public var ssoRegion: String
    public var defaultRegion: String
    public var isChina: Bool?

    public init(name: String, startUrl: String, ssoRegion: String, defaultRegion: String, isChina: Bool? = nil) {
        self.name = name
        self.startUrl = startUrl
        self.ssoRegion = ssoRegion
        self.defaultRegion = defaultRegion
        self.isChina = isChina
    }
}

public struct TokenCache: Codable, Hashable, Sendable {
    public var token: String
    public var expiresAt: Date
    public var startUrl: String
    /// Identifies one sign-in, even if AWS hands out the same token again.
    /// Absent in files from older versions.
    public var signInId: String?

    public init(token: String, expiresAt: Date, startUrl: String, signInId: String? = nil) {
        self.token = token
        self.expiresAt = expiresAt
        self.startUrl = startUrl
        self.signInId = signInId
    }

    public var isValid: Bool { expiresAt > Date() }

    /// Roles belong to a portal, region and sign-in. Cached roles recorded
    /// under another scope may no longer apply. The hash input is compact
    /// JSON exactly as awsesh's `serde_json` writes it, so both tools agree.
    public func roleScope(for session: SSOSession) -> String {
        let quote = Self.compactJSON
        let identity = signInId.map(quote)
            ?? "[\(quote(token)),\(quote(AwseshTime.string(expiresAt)))]"
        return sha256Hex("[\(quote(session.startUrl)),\(quote(session.ssoRegion)),\(identity)]")
    }

    /// Foundation's encoders differ from serde_json in how they escape
    /// slashes and control characters, so spell the string out here.
    private static func compactJSON(_ string: String) -> String {
        var json = "\""
        for scalar in string.unicodeScalars {
            switch scalar {
            case "\"": json += "\\\""
            case "\\": json += "\\\\"
            case "\u{08}": json += "\\b"
            case "\t": json += "\\t"
            case "\n": json += "\\n"
            case "\u{0C}": json += "\\f"
            case "\r": json += "\\r"
            case "\0"..<" ": json += String(format: "\\u%04x", scalar.value)
            default: json.unicodeScalars.append(scalar)
            }
        }
        return json + "\""
    }
}

public struct Account: Codable, Hashable, Sendable {
    public var accountId: String
    public var name: String
    public var roles: [String]
    /// False until the account's roles have been fetched. The awsesh desktop
    /// app loads them one account at a time, so this is routinely false.
    public var rolesLoaded: Bool
    public var region: String?

    public init(accountId: String, name: String, roles: [String], rolesLoaded: Bool, region: String? = nil) {
        self.accountId = accountId
        self.name = name
        self.roles = roles
        self.rolesLoaded = rolesLoaded
        self.region = region
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        accountId = try c.decode(String.self, forKey: .accountId)
        name = try c.decode(String.self, forKey: .name)
        roles = try c.decodeIfPresent([String].self, forKey: .roles) ?? []
        rolesLoaded = try c.decodeIfPresent(Bool.self, forKey: .rolesLoaded) ?? false
        region = try c.decodeIfPresent(String.self, forKey: .region)
    }
}

public struct AccountCache: Codable, Hashable, Sendable {
    public var accounts: [Account]
    /// Epoch milliseconds. awsesh only accepts an integer here.
    public var lastUpdated: Int64
    /// The `TokenCache.roleScope` the accounts' roles were fetched under.
    public var roleScope: String?

    public init(accounts: [Account], lastUpdated: Int64 = AccountCache.now(), roleScope: String? = nil) {
        self.accounts = accounts
        self.lastUpdated = lastUpdated
        self.roleScope = roleScope
    }

    public static func now() -> Int64 { AwseshTime.milliseconds(Date()) }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        accounts = try c.decode([Account].self, forKey: .accounts)
        // Older sesh-bar versions wrote fractional milliseconds.
        lastUpdated = Int64(exactly: try c.decode(Double.self, forKey: .lastUpdated).rounded(.down)) ?? 0
        roleScope = try c.decodeIfPresent(String.self, forKey: .roleScope)
    }

    /// This cache with roles from any other sign-in marked as not loaded.
    func scoped(to scope: String?) -> AccountCache {
        if let scope, scope == roleScope { return self }
        var copy = self
        for index in copy.accounts.indices {
            copy.accounts[index].roles = []
            copy.accounts[index].rolesLoaded = false
        }
        return copy
    }

    func account(_ accountId: String) -> Account? {
        accounts.first { $0.accountId == accountId }
    }
}

public struct RoleCredentials: Hashable, Sendable {
    public var accessKeyId: String
    public var secretAccessKey: String
    public var sessionToken: String
    public var expiration: Date

    public init(accessKeyId: String, secretAccessKey: String, sessionToken: String, expiration: Date) {
        self.accessKeyId = accessKeyId
        self.secretAccessKey = secretAccessKey
        self.sessionToken = sessionToken
        self.expiration = expiration
    }
}

public struct LastSelected: Codable, Hashable, Sendable {
    public var session: String?
    /// The account's name, not its ID.
    public var account: String?
    public var role: String?

    public init(session: String? = nil, account: String? = nil, role: String? = nil) {
        self.session = session
        self.account = account
        self.role = role
    }
}

public struct ActiveCredential: Codable, Hashable, Sendable {
    public var profileName: String
    public var accountId: String
    public var accountName: String
    public var roleName: String
    public var sessionName: String
    /// ISO string, kept as-is (matches the TS type, which is `string`).
    public var expiration: String
    public var isDefault: Bool
    public var region: String?

    public init(profileName: String, accountId: String, accountName: String, roleName: String,
                sessionName: String, expiration: String, isDefault: Bool, region: String? = nil) {
        self.profileName = profileName
        self.accountId = accountId
        self.accountName = accountName
        self.roleName = roleName
        self.sessionName = sessionName
        self.expiration = expiration
        self.isDefault = isDefault
        self.region = region
    }

    func isActive(at now: Date) -> Bool {
        AwseshTime.isActive(expiration: expiration, now: now)
    }
}

public struct LastSetCredential: Codable, Hashable, Sendable {
    public var profileName: String
    public var accountId: String
    public var accountName: String
    public var roleName: String
    public var sessionName: String
    public var region: String?
    public var setAt: String

    public init(profileName: String, accountId: String, accountName: String, roleName: String,
                sessionName: String, region: String? = nil, setAt: String) {
        self.profileName = profileName
        self.accountId = accountId
        self.accountName = accountName
        self.roleName = roleName
        self.sessionName = sessionName
        self.region = region
        self.setAt = setAt
    }
}
