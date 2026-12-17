import AwseshCore
import Foundation

// View-independent logic, kept apart so it can be unit tested.

/// `value` as a single POSIX shell word: unchanged when it only has
/// [A-Za-z0-9_-], otherwise in single quotes. Profile names from older
/// awsesh releases can hold spaces and other characters.
func shellQuoted(_ value: String) -> String {
    let safe = !value.isEmpty && value.unicodeScalars.allSatisfy {
        ("a"..."z" ~= $0) || ("A"..."Z" ~= $0) || ("0"..."9" ~= $0) || $0 == "_" || $0 == "-"
    }
    return safe ? value : "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

/// What to paste into a terminal to use a CLI profile there.
func exportCommand(profile: String) -> String {
    "export AWS_PROFILE=\(shellQuoted(profile))"
}

/// Every space-separated term of `search` must appear in some field.
func searchMatches(_ search: String, in fields: [String]) -> Bool {
    let terms = search.trimmingCharacters(in: .whitespaces).lowercased().split(separator: " ")
    guard !terms.isEmpty else { return true }
    let haystack = fields.joined(separator: " ").lowercased()
    return terms.allSatisfy { haystack.contains($0) }
}

func accountSearchFields(session: String, account: AccountInfo) -> [String] {
    [session, account.name, account.accountId] + account.roles
}

/// What a search can find an access set by: its name and each member's
/// alias, account name and ID, and role.
func accessSetSearchFields(name: String, members: [AccessSetMember]) -> [String] {
    [name] + members.flatMap { [$0.alias, $0.accountName ?? "", $0.accountId, $0.roleName] }
}

/// The ID `delta` rows away from `current`, clamped to the list's ends.
/// Without a (still listed) current row, the first or last one.
func movedSelection(in ids: [String], from current: String?, by delta: Int) -> String? {
    guard !ids.isEmpty else { return nil }
    guard let current, let index = ids.firstIndex(of: current) else {
        return delta >= 0 ? ids.first : ids.last
    }
    return ids[min(max(index + delta, 0), ids.count - 1)]
}

/// The index of the row for ⌘`number`, if there are that many.
func quickSelectIndex(_ number: Int, count: Int) -> Int? {
    (1...9).contains(number) && number <= count ? number - 1 : nil
}
