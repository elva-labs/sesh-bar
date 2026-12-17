import Foundation
import XCTest
@testable import AwseshCore

private let folder = "config/profile-groups"

private func member(_ alias: String, _ account: String, session: String = "Elva",
                    role: String = "Admin") -> AccessSetMember {
    AccessSetMember(alias: alias, sessionName: session, accountId: account, roleName: role)
}

private let prod = "111111111111", dev = "222222222222", other = "333333333333"

final class AccessSetEditingTests: XCTestCase {
    var sandbox: Sandbox!
    var service: AwseshService!

    override func setUpWithError() throws {
        sandbox = try Sandbox()
        service = sandbox.service(FakeSSO())
        try sandbox.addSession("Elva")
    }

    func set(_ name: String) throws -> AccessSet {
        try XCTUnwrap(service.accessSets().sets.first { $0.name == name })
    }

    func assertError(_ expected: AccessSetError, line: UInt = #line, _ body: () throws -> Void) {
        XCTAssertThrowsError(try body(), line: line) { XCTAssertEqual($0 as? AccessSetError, expected, line: line) }
    }

    func testWritesTheSharedFormat() throws {
        try sandbox.store.saveAccountCache(AccountCache(accounts: [
            Account(accountId: prod, name: "Production", roles: [], rolesLoaded: false)]), sessionName: "Elva")
        try service.saveAccessSet(name: "team", members: [member("prod", prod), member("dev", dev)])
        XCTAssertEqual(try sandbox.json("\(folder)/group-team.json"), .object([
            "name": .string("team"),
            "profiles": .array([("prod", prod), ("dev", dev)].map { alias, account in
                .object(["alias": .string(alias), "sessionName": .string("Elva"),
                         "accountId": .string(account), "roleName": .string("Admin")])
            }),
        ]))
        let set = try set("team")
        XCTAssertEqual(set.members.map(\.accountName), ["Production", nil])
        XCTAssertFalse(set.isCurrent)
    }

    func testOneUnreadableFileDoesNotHideTheOthers() throws {
        XCTAssertEqual(service.accessSets(), AccessSetList(sets: [], unreadable: []))
        try service.saveAccessSet(name: "good", members: [])
        try sandbox.write("{", to: "\(folder)/group-broken.json")
        try sandbox.write(#"{"name":"other","profiles":[]}"#, to: "\(folder)/group-misnamed.json")
        try sandbox.write(#"{"name":"bad","profiles":[{"alias":"default","sessionName":"E","accountId":"111111111111","roleName":"r"}]}"#,
                          to: "\(folder)/group-bad.json")
        try sandbox.write("{}", to: "\(folder)/README.json")
        let list = service.accessSets()
        XCTAssertEqual(list.sets.map(\.name), ["good"])
        XCTAssertEqual(list.unreadable.map(\.file),
                       ["group-bad.json", "group-broken.json", "group-misnamed.json"])
        XCTAssertTrue(list.unreadable.allSatisfy { !$0.message.isEmpty })
    }

    func testValidation() throws {
        func save(_ members: AccessSetMember..., name: String = "team") throws {
            try service.saveAccessSet(name: name, members: members)
        }
        for name in ["", "Team", "a b", "../x"] { XCTAssertThrowsError(try save(name: name)) }
        for bad in [member("default", prod), member("a.b", prod), member("a", "123"),
                    member("a", prod, role: "has space"), member("a", prod, session: " ")] {
            XCTAssertThrowsError(try save(bad), "\(bad)")
        }
        assertError(.duplicateAlias("a")) { try save(member("a", prod), member("a", dev)) }
        assertError(.duplicateAccount(accountId: prod, aliases: ["a", "b"])) {
            try save(member("a", prod), member("b", prod, role: "Dev"))
        }
        assertError(.unknownSession(alias: "a", session: "Nope")) { try save(member("a", prod, session: "Nope")) }
        try sandbox.addSession("Odd", region: "moon")
        assertError(.invalidSessionRegion("Odd")) { try save(member("a", prod, session: "Odd")) }
        XCTAssertEqual(service.accessSets(), AccessSetList(sets: [], unreadable: []))
    }

    /// Sets from before the one-profile-per-account rule can be reduced.
    func testDuplicateAccountsMayOnlyShrink() throws {
        let bindings = [member("a", prod), member("b", prod, role: "Dev"), member("c", prod, role: "Ops")]
        let encoded = try AwseshJSON.encode(AccessSetDefinition(name: "old", profiles: bindings.map(\.binding)))
        try sandbox.write(String(decoding: encoded, as: UTF8.self), to: "\(folder)/group-old.json")
        let original = try set("old")
        XCTAssertThrowsError(try service.saveAccessSet(name: "old", members: bindings, original: original))
        XCTAssertThrowsError(try service.saveAccessSet(
            name: "old", members: [bindings[0], member("b", prod, role: "Changed")], original: original))
        try service.saveAccessSet(name: "old", members: Array(bindings.prefix(2)), original: original)
        XCTAssertEqual(try set("old").members.map(\.alias), ["a", "b"])
    }

    func testDuplicateAccountsMayShrinkDuringARename() throws {
        let bindings = [member("a", prod), member("b", prod, role: "Dev"), member("c", prod, role: "Ops")]
        let encoded = try AwseshJSON.encode(AccessSetDefinition(name: "old", profiles: bindings.map(\.binding)))
        try sandbox.write(String(decoding: encoded, as: UTF8.self), to: "\(folder)/group-old.json")
        let original = try set("old")
        XCTAssertThrowsError(try service.saveAccessSet(name: "new", members: bindings, original: original))
        try service.saveAccessSet(name: "new", members: Array(bindings.prefix(2)), original: original)
        XCTAssertEqual(service.accessSets().sets.map(\.name), ["new"])
        XCTAssertEqual(try set("new").members.map(\.alias), ["a", "b"])
    }

    func testRenameConflictsAndRemoval() throws {
        try service.saveAccessSet(name: "one", members: [member("a", prod)])
        try service.saveAccessSet(name: "two", members: [])
        let one = try set("one")
        assertError(.alreadyExists("two")) { try self.service.saveAccessSet(name: "two", members: []) }
        assertError(.alreadyExists("two")) {
            try self.service.saveAccessSet(name: "two", members: one.members, original: one)
        }

        try service.saveAccessSet(name: "renamed", members: [member("b", dev)], original: one)
        XCTAssertEqual(service.accessSets().sets.map(\.name), ["renamed", "two"])

        // `one` is gone, and an edit elsewhere makes a loaded copy stale.
        assertError(.changed("one")) { try self.service.saveAccessSet(name: "one", members: [], original: one) }
        let stale = try set("renamed")
        try service.saveAccessSet(name: "renamed", members: [], original: stale)
        assertError(.changed("renamed")) { try self.service.saveAccessSet(name: "x", members: [], original: stale) }
        assertError(.changed("renamed")) { try self.service.removeAccessSet(stale) }
        try service.removeAccessSet(set("renamed"))
        XCTAssertEqual(service.accessSets().sets.map(\.name), ["two"])
        XCTAssertEqual(sandbox.strayFiles(), [])
    }
}

final class AccessSetActivationTests: XCTestCase {
    var sandbox: Sandbox!
    var sso: FakeSSO!
    var service: AwseshService!
    let members = [member("team-prod", prod), member("team-dev", dev, role: "Dev"),
                   member("team-other", other, session: "Other")]

    override func setUpWithError() throws {
        sandbox = try Sandbox()
        sso = FakeSSO()
        sso.accounts = [prod, dev, other].map {
            Account(accountId: $0, name: "name-\($0)", roles: [], rolesLoaded: false)
        }
        sso.roles = [prod: ["Admin"], dev: ["Dev", "Admin"], other: ["Admin"]]
        service = sandbox.service(sso)
        try sandbox.addSession("Elva")
        try sandbox.addSession("Other", region: "us-west-2")
        try service.saveAccessSet(name: "team", members: members)
    }

    var set: AccessSet? { service.accessSets().sets.first { $0.name == "team" } }

    /// Assuming must fail with the message and leave every file as it was.
    func assertRefused(_ message: String, line: UInt = #line) async throws {
        let files = ["aws/credentials", "data/storage/credentials/active.json"]
        func contents() -> [String?] { files.map { try? sandbox.text($0) } }
        let before = contents()
        await assertThrows(message, line: line) { try await self.service.assumeAccessSet(named: "team") }
        XCTAssertEqual(contents(), before, line: line)
        XCTAssertEqual(sandbox.strayFiles(), [], line: line)
    }

    func testAssumesAcrossSessionsWithoutTouchingDefault() async throws {
        let mine = "# mine\n[default]\naws_access_key_id = HANDS-OFF\n"
        try sandbox.write(mine, to: "aws/credentials")
        try sandbox.activate(other, profile: "unrelated")
        try sandbox.store.savePreferredRegion("eu-west-3", sessionName: "Elva", accountId: dev)

        try await service.assumeAccessSet(named: "team")

        // One account listing per session, then roles and credentials per member.
        XCTAssertEqual(sso.calls.filter { $0.hasPrefix("accounts") }.sorted(),
                       ["accounts tok-Elva", "accounts tok-Other"])
        XCTAssertEqual(sso.calls.filter { $0.hasPrefix("credentials") }.count, 3)
        let current = try service.current()
        XCTAssertEqual(current.map(\.profileName), ["unrelated", "team-prod", "team-dev", "team-other"])
        XCTAssertEqual(current.map(\.region), ["eu-north-1", "eu-north-1", "eu-west-3", "us-west-2"])
        XCTAssertEqual(current[1].accountName, "name-\(prod)")
        XCTAssertFalse(current.contains(where: \.isDefault))
        XCTAssertTrue(try sandbox.text("aws/credentials").hasPrefix(mine))

        XCTAssertEqual(set?.isCurrent, true)
        XCTAssertEqual(set?.liveProfiles, Array(current.dropFirst()))
        XCTAssertEqual(try service.currentSelection(),
                       .accessSet(name: "team", live: Array(current.dropFirst()), memberCount: 3))

        // Assuming again replaces its own profiles; clearing one leaves the rest.
        try await service.assumeAccessSet(named: "team")
        XCTAssertEqual(try service.current().count, 4)
        try service.clear(credential: current[1])
        XCTAssertEqual(set?.liveProfiles.map(\.profileName), ["team-dev", "team-other"])
        try sandbox.activate(other, profile: "single")
        XCTAssertEqual(set?.isCurrent, false)
    }

    func testRefusesNamesInUseBeforeContactingAWS() async throws {
        try sandbox.write("[team-dev]\na = 1\n", to: "aws/credentials")
        try await assertRefused("credentials profile team-dev already exists")

        try sandbox.write("", to: "aws/credentials")
        for header in ["profile team-dev", "profile 'team-dev'", "profile  \"team-dev\""] {
            try sandbox.write("[default]\n[\(header)]\nregion = x\n", to: "aws/config")
            try await assertRefused("config profile team-dev already exists")
        }
        try sandbox.write("[team-dev]\n[sso-session team-prod]\n", to: "aws/config") // not profiles
        try sandbox.activate(prod, role: "Dev", profile: "team-dev")
        try await assertRefused("tracked for a different account, role, or SSO session")
        XCTAssertEqual(sso.calls, [])
    }

    /// The user can't see or clear an expired credential, so it mustn't block.
    func testAnExpiredCredentialGivesItsProfileUp() async throws {
        try sandbox.write("""
            [{"profileName":"team-dev","sessionName":"Elva","accountId":"\(dev)","accountName":"dev","roleName":"Old",\
            "expiration":"2020-01-01T00:00:00.000Z","isDefault":false}]
            """, to: "data/storage/credentials/active.json")
        try sandbox.write("[team-dev]\naws_access_key_id = OLD\n", to: "aws/credentials")
        try await service.assumeAccessSet(named: "team")
        XCTAssertFalse(try sandbox.text("aws/credentials").contains("OLD"))
        let tracked = try sandbox.store.credentials.state().active.map(\.credential)
        XCTAssertEqual(tracked.filter { $0.profileName == "team-dev" }.map(\.roleName), ["Dev"])
    }

    func testEditedMembersAreNotLive() async throws {
        try await service.assumeAccessSet(named: "team")
        let assumed = try XCTUnwrap(set)
        XCTAssertEqual(assumed.liveMembers, assumed.members)

        // The same number of members, but one was never assumed.
        var edited = members
        edited[1].roleName = "Admin"
        try service.saveAccessSet(name: "team", members: edited, original: assumed)
        XCTAssertEqual(set?.isCurrent, true)
        XCTAssertEqual(set?.liveProfiles.count, 3)
        XCTAssertEqual(set?.liveMembers.map(\.alias), ["team-prod", "team-other"])
    }

    func testOneFailingMemberStopsTheSet() async throws {
        sso.roles[dev] = ["Admin"]
        try await assertRefused("Profile team-dev (SSO session Elva, account \(dev), role Dev): Role Dev is not available")
        // A role granted since the list was cached is found by asking again.
        sso.roles[dev] = ["Dev"]
        sso.failures["credentials \(other) Admin"] = TestFailure()
        try await assertRefused("Profile team-other (SSO session Other, account \(other), role Admin): test failure")
        sso.failures = [:]
        sso.expiresIn = -5
        try await assertRefused("expired credentials")
    }

    func testMissingOrRejectedSignInNamesTheSession() async throws {
        // Even when another member failed first.
        sso.failures = ["credentials \(prod) Admin": TestFailure(),
                        "credentials \(other) Admin": SSOServiceError.tokenRejected]
        try await assertRefused("Not signed in to Other")
        XCTAssertEqual(try service.sessions().map(\.authenticated), [true, false])
        sso.resetCalls()
        try await assertRefused("Not signed in to Other")
        XCTAssertEqual(sso.calls, [])
    }

    func testChangesDuringTheRequestsStopTheSet() async throws {
        let service = service!, sandbox = sandbox!, call = "credentials \(prod) Admin"
        sso.during[call] = { try sandbox.signIn("Other") }
        try await assertRefused("sign-in to Other changed")

        let original = try XCTUnwrap(set)
        sso.during[call] = {
            try service.saveAccessSet(name: "team", members: [original.members[0]], original: original)
        }
        try await assertRefused("changed in another client")
        try service.saveAccessSet(name: "team", members: members, original: XCTUnwrap(set))

        // A profile that appeared meanwhile isn't ours to overwrite.
        sso.during[call] = { try sandbox.write("[team-dev]\n", to: "aws/credentials") }
        await assertThrows("already exists") { try await service.assumeAccessSet(named: "team") }
        XCTAssertEqual(try sandbox.text("aws/credentials"), "[team-dev]\n")
    }

    func testRollsBackTheCredentialsFileWhenTheStateCannotBeWritten() async throws {
        try sandbox.activate(other, profile: "unrelated")
        let directory = sandbox.url("data/storage/credentials").path
        sso.during["credentials \(prod) Admin"] = {
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory)
        }
        try await assertRefused("Permission denied")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory)
    }

    func testEmptyMissingAndDuplicateSets() async throws {
        try service.saveAccessSet(name: "empty", members: [])
        await assertThrows("at least one profile") { try await self.service.assumeAccessSet(named: "empty") }
        await assertThrows("not found") { try await self.service.assumeAccessSet(named: "missing") }
        let old = AccessSetDefinition(name: "old", profiles: [member("a", prod), member("b", prod, role: "Dev")]
            .map(\.binding))
        try sandbox.write(String(decoding: AwseshJSON.encode(old), as: UTF8.self), to: "\(folder)/group-old.json")
        await assertThrows("several profiles: a, b") { try await self.service.assumeAccessSet(named: "old") }
    }
}
