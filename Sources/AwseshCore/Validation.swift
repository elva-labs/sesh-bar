import Foundation

/// Rules shared with awsesh for names and regions entered by the user.
/// Each check throws an error worth showing next to the field.
public enum AwseshValidation {
    public enum Failure: LocalizedError, Equatable {
        case sessionName
        case startUrl
        case region(String)
        case profileName
        case reservedAlias(String)
        case accessSetName

        public var errorDescription: String? {
            switch self {
            case .sessionName: return "A session name is required"
            case .startUrl: return "The SSO start URL must use HTTPS"
            case .region(let region): return "Invalid AWS region: \(region)"
            case .profileName:
                return "CLI profile names may use letters, digits, hyphens and underscores (up to 128 characters)"
            case .reservedAlias(let alias): return "\(alias) can't be used as a profile in an access set"
            case .accessSetName:
                return "Access set names may use lowercase letters, digits, hyphens and underscores (up to 128 characters)"
            }
        }
    }

    public static func sessionName(_ name: String) throws {
        guard !trimmed(name).isEmpty else { throw Failure.sessionName }
    }

    public static func startUrl(_ value: String) throws {
        guard let url = URLComponents(string: value), url.scheme?.lowercased() == "https",
              url.host?.isEmpty == false, (url.user ?? "").isEmpty, url.password == nil else {
            throw Failure.startUrl
        }
    }

    /// Looser than awsesh 1.6, which wants a two-letter prefix and so refuses
    /// the European Sovereign Cloud's `eusc-de-east-1`.
    public static func region(_ region: String) throws {
        guard matches(region, #"\A[a-z]{2,}(?:-[a-z]+)+-[0-9]+\z"#) else { throw Failure.region(region) }
    }

    /// A CLI profile name for a role or session. Applies when a name is saved:
    /// names that awsesh or older versions stored before the rule keep working.
    public static func profileName(_ name: String) throws {
        guard matches(name, #"\A[A-Za-z0-9_-]{1,128}\z"#) else { throw Failure.profileName }
    }

    /// A profile name inside an access set, which never touches `[default]`.
    public static func accessSetAlias(_ alias: String) throws {
        try profileName(alias)
        if alias.lowercased() == "default" || alias == "__proto__" { throw Failure.reservedAlias(alias) }
    }

    public static func accessSetName(_ name: String) throws {
        guard matches(name, #"\A[a-z0-9_-]{1,128}\z"#) else { throw Failure.accessSetName }
    }

    static func accountId(_ value: String) -> Bool { matches(value, #"\A[0-9]{12}\z"#) }
    static func roleName(_ value: String) -> Bool { matches(value, #"\A[A-Za-z0-9_+=,.@-]{1,64}\z"#) }

    private static func matches(_ value: String, _ pattern: String) -> Bool {
        value.range(of: pattern, options: .regularExpression) != nil
    }

    /// JavaScript's `trim`, which awsesh applies to names and INI values.
    static func trimmed(_ value: String) -> String {
        let scalars = value.unicodeScalars
        guard let first = scalars.firstIndex(where: { !isSpace($0) }),
              let last = scalars.lastIndex(where: { !isSpace($0) }) else { return "" }
        return String(scalars[first...last])
    }

    static func isSpace(_ scalar: Unicode.Scalar) -> Bool {
        scalar == "\u{feff}" || (scalar != "\u{85}" && scalar.properties.isWhitespace)
    }
}
