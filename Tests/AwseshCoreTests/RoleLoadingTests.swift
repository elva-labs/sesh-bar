import Foundation
import XCTest
@testable import AwseshCore

/// Role caching across sign-ins, and switching without a loaded role.
final class RoleLoadingTests: XCTestCase {
    var sandbox: Sandbox!
    var sso: FakeSSO!
    var service: AwseshService!
    var scope: String!
    let prod = "111111111111", dev = "222222222222"

    override func setUpWithError() throws {
        sandbox = try Sandbox()
        sso = FakeSSO()
        sso.accounts = [Account(accountId: prod, name: "prod", roles: [], rolesLoaded: false),
                        Account(accountId: dev, name: "dev", roles: [], rolesLoaded: false)]
        sso.roles = [prod: ["ReadOnlyAccess", "AdministratorAccess"], dev: ["Developer"]]
        service = sandbox.service(sso)
        try sandbox.addSession("Elva")
        scope = try sandbox.signIn("Elva")
    }

    /// The state the desktop app leaves: accounts listed, roles not.
    func cacheLazily(scope: String?) throws {
        try sandbox.store.saveAccountCache(AccountCache(accounts: sso.accounts, roleScope: scope),
                                           sessionName: "Elva")
    }

    func account(_ id: String) throws -> AccountInfo {
        try XCTUnwrap(service.accounts(session: "Elva").first { $0.accountId == id })
    }

    func testSwitchingLoadsRolesAndPicksTheMostPrivileged() async throws {
        try cacheLazily(scope: scope)
        XCTAssertFalse(try account(prod).rolesLoaded)
        XCTAssertNil(try account(prod).defaultRole)

        try await service.setCredentials(session: "Elva", account: prod, role: "")
        XCTAssertEqual(sso.calls, ["roles \(prod)", "credentials \(prod) AdministratorAccess"])
        XCTAssertTrue(try account(prod).rolesLoaded)
        XCTAssertFalse(try account(dev).rolesLoaded)
        XCTAssertEqual(try account(prod).preferredRole, "AdministratorAccess")

        // Cached now, so the next switch goes straight to the credentials.
        sso.resetCalls()
        try await service.setCredentials(session: "Elva", account: prod, role: "ReadOnlyAccess")
        XCTAssertEqual(sso.calls, ["credentials \(prod) ReadOnlyAccess"])
    }

    func testPreferredRoleWinsOnlyWhileAvailable() async throws {
        try cacheLazily(scope: scope)
        try sandbox.store.savePreferredRole("ReadOnlyAccess", sessionName: "Elva", accountId: prod)
        try sandbox.store.savePreferredRole("Gone", sessionName: "Elva", accountId: dev)
        try await service.setCredentials(session: "Elva", account: prod)
        try await service.setCredentials(session: "Elva", account: dev)
        XCTAssertEqual(try service.current().map(\.roleName), ["Developer"]) // both use [default]
        XCTAssertTrue(sso.calls.contains("credentials \(prod) ReadOnlyAccess"))
    }

    func testUnavailableAndMissingRolesAreErrors() async throws {
        try cacheLazily(scope: scope)
        await assertThrows("Role Nope is not available for prod") {
            try await self.service.setCredentials(session: "Elva", account: self.prod, role: "Nope")
        }
        sso.roles[dev] = []
        await assertThrows("No role available for dev") {
            try await self.service.setCredentials(session: "Elva", account: self.dev)
        }
        XCTAssertFalse(sandbox.exists("aws/credentials"))
    }

    func testRolesFromAnotherSignInDoNotCount() async throws {
        _ = try await service.refreshAccounts(session: "Elva")
        XCTAssertTrue(try account(prod).rolesLoaded)
        try sandbox.signIn("Elva")
        XCTAssertFalse(try account(prod).rolesLoaded)
        XCTAssertEqual(try account(prod).roles, [])

        sso.resetCalls()
        let loaded = try await service.loadRoles(session: "Elva", accountId: dev)
        XCTAssertEqual(loaded.roles, ["Developer"])
        // The old roles of the account next to it must not come back with the new scope.
        XCTAssertFalse(try account(prod).rolesLoaded)
        _ = try await service.loadRoles(session: "Elva", accountId: dev)
        XCTAssertEqual(sso.calls, ["roles \(dev)"])
        _ = try await service.loadRoles(session: "Elva", accountId: dev, refresh: true)
        XCTAssertEqual(sso.calls.count, 2)
    }

    func testRefreshKeepsRolesItCouldNotReach() async throws {
        _ = try await service.refreshAccounts(session: "Elva")
        sso.roles[prod] = ["New"]
        sso.failures["roles \(dev)"] = TestFailure()
        await assertThrows("test failure") { try await self.service.refreshAccounts(session: "Elva") }
        XCTAssertEqual(try account(prod).roles, ["New"])
        XCTAssertEqual(try account(dev).roles, ["Developer"])
    }

    func testRefreshRepairsAnUnreadableCache() async throws {
        try cacheLazily(scope: scope)
        let cache = "data/storage/accounts/by-name/\(sha256Hex("Elva")).json"
        try sandbox.write("{", to: cache)
        XCTAssertThrowsError(try service.accounts(session: "Elva"))
        _ = try await service.refreshAccounts(session: "Elva")
        XCTAssertEqual(try account(dev).roles, ["Developer"])
    }

    func testSignOutCanBeRetriedWhenClearingFails() async throws {
        try cacheLazily(scope: scope)
        try await service.setCredentials(session: "Elva", account: prod)
        try sandbox.withReadOnly("aws") {
            XCTAssertThrowsError(try service.signOut(session: "Elva"))
        }
        XCTAssertEqual(try service.sessions().map(\.authenticated), [true])
        XCTAssertEqual(try service.current().count, 1)

        try service.signOut(session: "Elva")
        XCTAssertEqual(try service.sessions().map(\.authenticated), [false])
        XCTAssertEqual(try service.current(), [])
        XCTAssertEqual(try CredentialsFile.listProfiles(awsDir: sandbox.paths.awsDir), [])
    }

    func testTheActiveCredentialIsTheOneActivatedLast() throws {
        func active() throws -> String? {
            AwseshService.activeCredential(in: try service.current(),
                                           selection: try service.currentSelection())?.profileName
        }
        XCTAssertNil(try active())
        try sandbox.activate("1", profile: "one")
        try sandbox.activate("2", profile: "two")
        let three = try sandbox.activate("3", profile: "three")
        XCTAssertEqual(try active(), "three")
        // With the last one cleared nothing is selected: the newest counts.
        try service.clear(credential: CredentialInfo(three))
        XCTAssertNil(try service.currentSelection())
        XCTAssertEqual(try active(), "two")
        try sandbox.activate("4")
        try sandbox.activate("1", profile: "one")
        XCTAssertEqual(try active(), "default")

        let live = try service.current()
        XCTAssertEqual(AwseshService.activeCredential(
            in: Array(live.dropFirst(2)), selection: .accessSet(name: "x", live: [live[2]], memberCount: 2)), live[2])
    }

    func testProfileNamesShowBeforeRolesLoad() throws {
        try cacheLazily(scope: nil)
        try sandbox.store.saveProfileName("prod-ro", sessionName: "Elva", accountName: "prod",
                                          roleName: "ReadOnlyAccess")
        XCTAssertEqual(try account(prod).profileNames, ["ReadOnlyAccess": "prod-ro"])
    }

    func testRejectedTokenIsDropped() async throws {
        try cacheLazily(scope: scope)
        sso.failures["roles \(prod)"] = SSOServiceError.tokenRejected
        await assertThrows("Not signed in to Elva") {
            try await self.service.setCredentials(session: "Elva", account: self.prod)
        }
        XCTAssertEqual(try service.sessions().map(\.authenticated), [false])
    }

    func testASignInDuringARequestInvalidatesItsResult() async throws {
        try cacheLazily(scope: scope)
        let sandbox = sandbox!
        sso.during["credentials \(prod) AdministratorAccess"] = { try sandbox.signIn("Elva") }
        await assertThrows("sign-in to Elva changed") {
            try await self.service.setCredentials(session: "Elva", account: self.prod)
        }
        XCTAssertFalse(sandbox.exists("aws/credentials"))
        XCTAssertEqual(try service.sessions().map(\.authenticated), [true])
    }

    func testClearAndConsoleForOneCredential() async throws {
        try cacheLazily(scope: scope)
        try await service.setCredentials(session: "Elva", account: prod)
        try service.savePreferences(session: "Elva", accountId: dev, accountName: "dev", defaultRole: nil,
                                    region: nil, profileNamesByRole: ["Developer": "dev"])
        try await service.setCredentials(session: "Elva", account: dev)
        let credentials = try service.current()
        XCTAssertEqual(credentials.map(\.profileName), ["default", "dev"])
        XCTAssertEqual(try service.currentSelection(), .single(credentials[1]))
        XCTAssertEqual(try service.consoleURL(for: credentials[1]).absoluteString,
                       "https://elva.awsapps.com/start/#/console?account_id=\(dev)&role_name=Developer")
        try service.clear(credential: credentials[1])
        XCTAssertEqual(try service.current(), [credentials[0]])
        XCTAssertNil(try service.currentSelection())
        XCTAssertThrowsError(try service.clear(credential: credentials[1]))
    }
}

/// The stricter naming rule applies when a name is saved, not when it's used.
final class ProfileNameRuleTests: XCTestCase {
    func testOldNamesKeepWorkingButNewOnesAreChecked() async throws {
        let sandbox = try Sandbox()
        let sso = FakeSSO()
        sso.accounts = [Account(accountId: "111111111111", name: "prod", roles: ["Admin", "Dev"], rolesLoaded: true)]
        let service = sandbox.service(sso)
        try sandbox.addSession("Elva")
        _ = try await service.refreshAccounts(session: "Elva")
        try sandbox.write(#"{"Elva":{"prod":{"Admin":"old.name"}}}"#,
                          to: "data/storage/preference/profile-names.json")
        try await service.setCredentials(session: "Elva", account: "prod")
        XCTAssertEqual(try service.current().map(\.profileName), ["old.name"])

        func save(_ names: [String: String], region: String = "") throws {
            try service.savePreferences(session: "Elva", accountId: "111111111111", accountName: "prod",
                                        defaultRole: "Dev", region: region, profileNamesByRole: names)
        }
        XCTAssertThrowsError(try save(["Admin": "old.name", "Dev": "also.bad"]))
        XCTAssertThrowsError(try save([:], region: "nowhere"))
        // Nothing is saved when one value is wrong.
        XCTAssertEqual(try sandbox.store.preferredRoles(sessionName: "Elva"), ["111111111111": "Admin"])
        try save(["Admin": "old.name", "Dev": "good-name"])
        XCTAssertEqual(try sandbox.store.profileNames(sessionName: "Elva", accountName: "prod"),
                       ["Admin": "old.name", "Dev": "good-name"])

        let session = try XCTUnwrap(sandbox.store.session(named: "Elva"))
        XCTAssertThrowsError(try service.saveSession(session, profileName: "a.b"))
        try service.sessionProfiles.setProfile("a.b", session: "Elva")
        XCTAssertNoThrow(try service.saveSession(session, profileName: "a.b"))
    }
}
