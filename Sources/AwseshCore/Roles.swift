import Foundation

/// Lower rank = more privileged.
public func roleRank(_ role: String) -> Int {
    let lower = role.lowercased()
    if lower.contains("admin") { return 0 }
    if lower.contains("power") { return 1 }
    if lower.contains("readonly") || lower.contains("read-only")
        || lower.contains("viewonly") || lower.contains("view-only") { return 3 }
    return 2
}

/// The preferred role when it's available, otherwise the most privileged one.
public func defaultRole(of roles: [String], preferred: String?) -> String? {
    if let preferred, roles.contains(preferred) { return preferred }
    return roles.min { roleRank($0) < roleRank($1) }
}

/// The profile name awsesh proposes for an account and role, such as
/// `acme-prod-administratoraccess`. Always valid in an access set.
public func suggestedProfileName(accountName: String, accountId: String, role: String) -> String {
    func normalize(_ value: String) -> String {
        value.unicodeScalars
            .split { !($0.isASCII && $0.properties.isAlphabetic) && !("0"..."9" ~= $0) }
            .map { String($0) }
            .joined(separator: "-")
            .lowercased()
    }
    func trimmingHyphens(_ value: Substring) -> String {
        String(value.reversed().drop { $0 == "-" }.reversed())
    }
    var account = normalize(accountName)
    if account.isEmpty { account = accountId }
    var roleName = normalize(role)
    if roleName.isEmpty { roleName = "role" }
    roleName = String(roleName.prefix(64))
    return "\(trimmingHyphens(account.prefix(127 - roleName.count)))-\(trimmingHyphens(roleName[...]))"
}
