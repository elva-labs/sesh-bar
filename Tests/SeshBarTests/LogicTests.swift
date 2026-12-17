import AwseshCore
import XCTest
@testable import SeshBar

final class LogicTests: XCTestCase {
    func testShellQuotingLeavesSafeNamesAlone() {
        XCTAssertEqual(shellQuoted("acme-prod_admin1"), "acme-prod_admin1")
        XCTAssertEqual(exportCommand(profile: "dev"), "export AWS_PROFILE=dev")
    }

    func testShellQuotingQuotesEverythingElse() {
        XCTAssertEqual(shellQuoted(""), "''")
        XCTAssertEqual(shellQuoted("my profile"), "'my profile'")
        XCTAssertEqual(shellQuoted("a.b"), "'a.b'")
        XCTAssertEqual(shellQuoted("it's"), "'it'\\''s'")
        XCTAssertEqual(shellQuoted("$(rm -rf ~);`x`"), "'$(rm -rf ~);`x`'")
        XCTAssertEqual(shellQuoted("é"), "'é'")
        XCTAssertEqual(exportCommand(profile: "a b"), "export AWS_PROFILE='a b'")
    }

    private let members = [
        AccessSetMember(alias: "acme-prod-admin", sessionName: "main", accountId: "111122223333",
                        accountName: "Acme Production", roleName: "AWSAdministratorAccess"),
        AccessSetMember(alias: "logs", sessionName: "main", accountId: "444455556666",
                        accountName: nil, roleName: "ReadOnly"),
    ]

    func testSetSearchMatchesNameAliasAccountIdAndRole() {
        let fields = accessSetSearchFields(name: "platform", members: members)
        for term in ["platform", "PROD-admin", "logs", "acme production", "4444", "administrator", "readonly"] {
            XCTAssertTrue(searchMatches(term, in: fields), term)
        }
        XCTAssertTrue(searchMatches("  ", in: fields))
        XCTAssertTrue(searchMatches("prod admin", in: fields), "every term, in any field")
        XCTAssertFalse(searchMatches("staging", in: fields))
        XCTAssertFalse(searchMatches("platform staging", in: fields))
    }

    func testSelectionMovesAndClamps() {
        let ids = ["a", "set/b", "c"]
        XCTAssertNil(movedSelection(in: [], from: "a", by: 1))
        XCTAssertEqual(movedSelection(in: ids, from: nil, by: 1), "a")
        XCTAssertEqual(movedSelection(in: ids, from: nil, by: -1), "c")
        XCTAssertEqual(movedSelection(in: ids, from: "gone", by: 1), "a")
        XCTAssertEqual(movedSelection(in: ids, from: "a", by: 1), "set/b")
        XCTAssertEqual(movedSelection(in: ids, from: "set/b", by: 1), "c")
        XCTAssertEqual(movedSelection(in: ids, from: "c", by: 1), "c")
        XCTAssertEqual(movedSelection(in: ids, from: "a", by: -1), "a")
    }

    func testQuickSelectWithNothingStarredDoesNotTrap() {
        XCTAssertNil(quickSelectIndex(1, count: 0))
        XCTAssertNil(quickSelectIndex(3, count: 2))
        XCTAssertNil(quickSelectIndex(0, count: 2))
        XCTAssertEqual(quickSelectIndex(2, count: 2), 1)
        XCTAssertNil(quickSelectIndex(10, count: 12))
    }

    /// SwiftUI skips a row whose entry compares equal, so an entry must differ
    /// when its roles or preferences do, or a click uses the old ones.
    @MainActor
    func testEntriesWithTheSameIDDifferWhenTheirContentsDo() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AwseshStore(paths: AwseshPaths(configDir: root.appending(path: "config"),
                                                   dataDir: root.appending(path: "data"),
                                                   awsDir: root.appending(path: "aws")))
        let service = AwseshService(store: store, starred: StarredStore(directory: root),
                                    sessionProfiles: SessionProfileStore(directory: root))
        try service.saveSession(SSOSession(name: "acme", startUrl: "https://acme.awsapps.com/start",
                                           ssoRegion: "eu-west-1", defaultRegion: "eu-west-1"))
        try store.saveAccountCache(AccountCache(accounts: [
            Account(accountId: "111122223333", name: "prod", roles: [], rolesLoaded: false),
        ], lastUpdated: 0), sessionName: "acme")
        func entry() throws -> AppState.Entry {
            AppState.Entry(session: try XCTUnwrap(service.sessions().first),
                           account: try XCTUnwrap(service.accounts(session: "acme").first))
        }
        let before = try entry()
        XCTAssertEqual(before, try entry())
        try service.savePreferences(session: "acme", accountId: "111122223333", accountName: "prod",
                                    defaultRole: "ReadOnly", region: nil, profileNamesByRole: [:])
        let after = try entry()
        XCTAssertEqual(before.id, after.id)
        XCTAssertNotEqual(before, after)
    }
}
