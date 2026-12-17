import Foundation
import XCTest
@testable import AwseshCore

private let statePath = "data/storage/credentials/active.json"

final class CredentialsFileEditTests: XCTestCase {
    var sandbox: Sandbox!
    override func setUpWithError() throws { sandbox = try Sandbox() }

    func replace(_ name: String, region: String? = "eu-north-1") throws {
        try CredentialsFile.write([.init(name: name, credentials: sandbox.credentials("NEW"), region: region)],
                                  awsDir: sandbox.paths.awsDir.path)
    }

    func testReplacesOnlyTheTargetSection() throws {
        let before = "# mine\n\n  [ keep ] ; note\naws_access_key_id=A   \nodd line\n\n; about dev\n[dev]\nold = 1\n\n"
        let after = "[last]\n\tregion = x\n# the end, no newline"
        try sandbox.write(before + after, to: "aws/credentials")
        try replace("dev")
        let section = "[dev]\naws_access_key_id = NEW\naws_secret_access_key = secret\naws_session_token = session\nregion = eu-north-1\n\n"
        XCTAssertEqual(try sandbox.text("aws/credentials"),
                       before.replacingOccurrences(of: "[dev]\nold = 1\n\n", with: section) + after)
        XCTAssertEqual(try sandbox.permissions("aws/credentials"), 0o600)

        try CredentialsFile.remove(["dev"], awsDir: sandbox.paths.awsDir.path)
        XCTAssertEqual(try sandbox.text("aws/credentials"),
                       before.replacingOccurrences(of: "[dev]\nold = 1\n\n", with: "") + after)
        XCTAssertEqual(sandbox.strayFiles(), [])
    }

    /// Comments above a header are about that section, not the one before it.
    func testKeepsTheCommentsAboveTheNextSection() throws {
        let rest = "# work account\n\n; ask Kim\n[work]\nb = 2\n# the end"
        try sandbox.write("[dev]\na = 1\n# inside\nc = 3\n\n" + rest, to: "aws/credentials")
        for _ in 1...2 { // again, to see that nothing piles up
            try replace("dev", region: nil)
            XCTAssertEqual(try sandbox.text("aws/credentials"),
                           "[dev]\naws_access_key_id = NEW\naws_secret_access_key = secret\naws_session_token = session\n\n" + rest)
        }
        try CredentialsFile.remove(["dev"], awsDir: sandbox.paths.awsDir.path)
        XCTAssertEqual(try sandbox.text("aws/credentials"), rest)
        try CredentialsFile.remove(["work"], awsDir: sandbox.paths.awsDir.path)
        XCTAssertEqual(try sandbox.text("aws/credentials"), "# work account\n\n; ask Kim\n# the end")

        try sandbox.write("[dev]\r\na = 1\r\n\r\n# work\r\n[work]\r\n", to: "aws/credentials")
        try CredentialsFile.remove(["dev"], awsDir: sandbox.paths.awsDir.path)
        XCTAssertEqual(try sandbox.text("aws/credentials"), "# work\r\n[work]\r\n")
    }

    func testAppendsAfterAMissingFinalNewlineAndKeepsCRLF() throws {
        try sandbox.write("[keep]\r\na = 1", to: "aws/credentials")
        try replace("dev", region: nil)
        XCTAssertEqual(try sandbox.text("aws/credentials"),
                       "[keep]\r\na = 1\r\n[dev]\r\naws_access_key_id = NEW\r\naws_secret_access_key = secret\r\naws_session_token = session\r\n\r\n")
        try replace("keep", region: nil)
        XCTAssertEqual(try CredentialsFile.listProfiles(awsDir: sandbox.paths.awsDir), ["keep", "dev"])
        XCTAssertFalse(try sandbox.text("aws/credentials").contains("a = 1"))
    }

    func testPreservesBytesThatAreNotUTF8() throws {
        let original = Data("[keep]\nname = \u{20}".utf8) + Data([0xff, 0xfe, 0x0a])
        try sandbox.write("", to: "aws/credentials")
        try original.write(to: sandbox.url("aws/credentials"))
        try replace("dev")
        XCTAssertTrue(try Data(contentsOf: sandbox.url("aws/credentials")).starts(with: original))
    }

    func testDropsDuplicateSections() throws {
        try sandbox.write("[dev]\na=1\n[keep]\n[dev]\na=2\n", to: "aws/credentials")
        try replace("dev")
        XCTAssertEqual(try sandbox.text("aws/credentials").components(separatedBy: "[dev]").count, 2)
        XCTAssertEqual(try CredentialsFile.listProfiles(awsDir: sandbox.paths.awsDir), ["dev", "keep"])
    }

    func testFollowsASymlinkedFile() throws {
        try sandbox.write("[keep]\na = 1\n", to: "dotfiles/aws-credentials")
        try FileManager.default.createDirectory(at: sandbox.paths.awsDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: sandbox.url("aws/credentials"),
                                                   withDestinationURL: sandbox.url("dotfiles/aws-credentials"))
        try replace("dev")
        XCTAssertNoThrow(try FileManager.default.destinationOfSymbolicLink(
            atPath: sandbox.url("aws/credentials").path))
        XCTAssertTrue(try sandbox.text("dotfiles/aws-credentials").hasPrefix("[keep]\na = 1\n[dev]\n"))
        XCTAssertTrue(sandbox.exists("dotfiles/.aws-credentials.sesh.lock"))

        try FileManager.default.removeItem(at: sandbox.url("dotfiles/aws-credentials"))
        XCTAssertThrowsError(try replace("dev")) // a dangling link isn't replaced
    }

    func testRejectsNamesAndValuesThatWouldCorruptTheFile() throws {
        for name in ["", " dev", "dev]", "a\nb", "a\r\nb", "a\u{2028}b"] {
            XCTAssertThrowsError(try replace(name), name.debugDescription)
        }
        XCTAssertThrowsError(try replace("dev", region: "eu\r\n[x]"))
        var bad = sandbox.credentials()
        bad.sessionToken = "a\r\nb"
        XCTAssertThrowsError(try CredentialsFile.write([.init(name: "dev", credentials: bad, region: nil)],
                                                       awsDir: sandbox.paths.awsDir.path))
        XCTAssertFalse(sandbox.exists("aws/credentials"))
        try replace("my.old profile") // legal in INI, so still writable
    }

    func testRestoresTheFileWhenTheCommitFails() throws {
        try sandbox.write("[keep]\na = 1\n", to: "aws/credentials")
        let aws = sandbox.paths.awsDir.path
        XCTAssertThrowsError(try CredentialsFile.write(
            [.init(name: "dev", credentials: sandbox.credentials(), region: nil)], awsDir: aws) {
                XCTAssertTrue(try self.sandbox.text("aws/credentials").contains("[dev]"))
                throw TestFailure()
            }) { XCTAssertEqual($0 as? TestFailure, TestFailure()) }
        XCTAssertEqual(try sandbox.text("aws/credentials"), "[keep]\na = 1\n")
        XCTAssertEqual(sandbox.strayFiles(), [])
    }
}

final class CredentialStateTests: XCTestCase {
    var sandbox: Sandbox!
    var store: AwseshStore { sandbox.store }
    override func setUpWithError() throws { sandbox = try Sandbox() }

    func entry(_ profile: String, account: String = "111111111111", expires: String = "2099-01-01T00:00:00.000Z",
               extra: String = "") -> String {
        #"{"profileName":"\#(profile)","sessionName":"Elva","accountId":"\#(account)","accountName":"prod","roleName":"Admin","expiration":"\#(expires)","isDefault":\#(profile == "default")\#(extra)}"#
    }

    func lastSet(_ profile: String) -> String {
        #"{"profileName":"\#(profile)","sessionName":"Elva","accountId":"111111111111","accountName":"prod","roleName":"Admin","setAt":"2026-01-01T00:00:00.000Z"}"#
    }

    func testLegacyArrayTakesItsSelectionFromLastSet() throws {
        try sandbox.write("[\(entry("default")),\(entry("dev", account: "222222222222"))]", to: statePath)
        XCTAssertEqual(try store.currentSelection(), .profiles(try store.activeCredentials()))

        try sandbox.write(lastSet("default"), to: "data/storage/credentials/last-set.json")
        XCTAssertEqual(try store.currentSelection(), .single(try store.activeCredentials()[0]))

        // A last-set for something no longer tracked selects nothing in particular.
        try sandbox.write(lastSet("gone"), to: "data/storage/credentials/last-set.json")
        XCTAssertEqual(try store.currentSelection(), .profiles(try store.activeCredentials()))
    }

    func testWritingMigratesTheLegacyArray() throws {
        let last = lastSet("default")
        try sandbox.write("[\(entry("default")),\(entry("dev", account: "222222222222"))]", to: statePath)
        try sandbox.write(last, to: "data/storage/credentials/last-set.json")
        try store.credentials.clear(profileName: "dev", sessionName: "Elva",
                                    accountId: "222222222222", roleName: "Admin")

        let state = try XCTUnwrap(sandbox.json(statePath).object)
        XCTAssertEqual(state["selection"]?.object?["kind"], .string("single"))
        XCTAssertEqual(state["selection"]?.object?["activationId"], .string("legacy:2026-01-01T00:00:00.000Z"))
        XCTAssertEqual(try store.currentSelection(), .single(try store.activeCredentials()[0]))
        XCTAssertEqual(try sandbox.text("data/storage/credentials/last-set.json"), last)
    }

    func testReadsTheObjectFormAndKeepsWhatItDoesNotKnow() throws {
        let set = """
        {"active":[\(entry("a", extra: #","activationId":"x","region":"eu-north-1","future":{"n":1}"#)),
                   \(entry("old", account: "333333333333", expires: "2020-01-01T00:00:00.000Z"))],
         "selection":{"kind":"access-set","activationId":"x","name":"team","setAt":"2026-01-01T00:00:00.000Z",
                      "profiles":[\(entry("a")),\(entry("b", account: "222222222222"))]},
         "schema":7}
        """
        try sandbox.write(set, to: statePath)
        guard case .accessSet("team", _, let members, let live)? = try store.currentSelection() else {
            return XCTFail("expected an access set")
        }
        XCTAssertEqual(members.map(\.profileName), ["a", "b"])
        XCTAssertEqual(live.map(\.profileName), ["a"])
        XCTAssertEqual(live.first?.region, "eu-north-1")

        try sandbox.activate("444444444444", profile: "new")
        let state = try XCTUnwrap(sandbox.json(statePath).object)
        XCTAssertEqual(state["schema"], .integer(7))
        guard case .array(let active)? = state["active"] else { return XCTFail("no active list") }
        // The expired entry stays on file; only reads skip it.
        XCTAssertEqual(active.map { $0.object?["profileName"]?.string }, ["a", "old", "new"])
        XCTAssertEqual(active[0].object?["future"], .object(["n": .integer(1)]))
        XCTAssertEqual(active[0].object?["activationId"], .string("x"))
        XCTAssertEqual(try store.activeCredentials().map(\.profileName), ["a", "new"])
    }

    func testAnUnknownSelectionDoesNotHideTheCredentials() throws {
        try sandbox.write(#"{"active":[\#(entry("a"))],"selection":{"kind":"later","x":1}}"#, to: statePath)
        XCTAssertNil(try store.currentSelection())
        XCTAssertEqual(try store.activeCredentials().count, 1)
    }

    func testBrokenStateIsReportedNotOverwritten() throws {
        for broken in ["", "{", "3", #"{"selection":null}"#, #"{"active":[{"profileName":"x"}]}"#] {
            try sandbox.write(broken, to: statePath)
            XCTAssertThrowsError(try store.activeCredentials(), broken)
            XCTAssertThrowsError(try sandbox.activate("111111111111"), broken)
            XCTAssertEqual(try sandbox.text(statePath), broken)
        }
    }

    func testSameRoleMayBeLiveInSeveralProfiles() throws {
        try sandbox.activate("111111111111", profile: "one")
        let two = try sandbox.activate("111111111111", profile: "two")
        XCTAssertEqual(try store.activeCredentials().map(\.profileName), ["one", "two"])
        XCTAssertEqual(try store.currentSelection(), .single(two))

        // A profile holds one credential.
        try sandbox.activate("222222222222", profile: "one")
        XCTAssertEqual(try store.activeCredentials().map(\.accountId), ["111111111111", "222222222222"])

        // Clearing one profile leaves the same role live in another.
        try sandbox.activate("111111111111", profile: "three")
        try store.credentials.clear(profileName: "two", sessionName: "Elva",
                                    accountId: "111111111111", roleName: "Admin")
        XCTAssertEqual(try store.activeCredentials().map(\.profileName), ["one", "three"])
        XCTAssertEqual(try CredentialsFile.listProfiles(awsDir: sandbox.paths.awsDir), ["one", "three"])
    }

    func testClearingRefusesAProfileWithAnotherIdentity() throws {
        try sandbox.activate("111111111111", profile: "dev")
        let before = (try sandbox.text(statePath), try sandbox.text("aws/credentials"))
        for (session, account, role) in [("Elva", "222222222222", "Admin"), ("Elva", "111111111111", "Other"),
                                         ("Other", "111111111111", "Admin")] {
            XCTAssertThrowsError(try store.credentials.clear(profileName: "dev", sessionName: session,
                                                             accountId: account, roleName: role))
        }
        XCTAssertThrowsError(try store.credentials.clear(profileName: "untracked", sessionName: "Elva",
                                                         accountId: "111111111111", roleName: "Admin"))
        XCTAssertEqual(try sandbox.text(statePath), before.0)
        XCTAssertEqual(try sandbox.text("aws/credentials"), before.1)
    }

    /// Older awsesh releases could leave one profile tracked for two sessions.
    private func writeSharedProfile() throws {
        func entry(_ session: String, _ account: String, _ expiration: String) -> String {
            #"{"profileName":"work","accountId":"\#(account)","accountName":"a","roleName":"Admin","sessionName":"\#(session)","expiration":"\#(expiration)","isDefault":false}"#
        }
        try sandbox.write("[\(entry("Old", "111111111111", "2020-01-01T00:00:00.000Z")),\(entry("Elva", "222222222222", "2099-01-01T00:00:00.000Z"))]", to: statePath)
        try sandbox.write("[work]\na = 1\n[keep]\nb = 2\n", to: "aws/credentials")
    }

    func testAnExpiredEntryDoesNotBlockClearingItsProfile() throws {
        try writeSharedProfile()
        try sandbox.store.credentials.clear(profileName: "work", sessionName: "Elva",
                                            accountId: "222222222222", roleName: "Admin")
        XCTAssertEqual(try sandbox.text("aws/credentials"), "[keep]\nb = 2\n")
        XCTAssertTrue(try sandbox.store.credentials.state().active.isEmpty)
    }

    func testAnExpiredEntryDoesNotBlockClearingTheOtherSession() throws {
        try writeSharedProfile()
        try sandbox.store.credentials.clearSession("Elva")
        XCTAssertEqual(try sandbox.text("aws/credentials"), "[keep]\nb = 2\n")
        XCTAssertTrue(try sandbox.store.credentials.state().active.isEmpty)
    }

    func testClearingTheExpiredSessionKeepsTheLiveProfile() throws {
        try writeSharedProfile()
        try sandbox.store.credentials.clearSession("Old")
        XCTAssertEqual(try sandbox.text("aws/credentials"), "[work]\na = 1\n[keep]\nb = 2\n")
        XCTAssertEqual(try sandbox.store.activeCredentials().map(\.sessionName), ["Elva"])
    }

    func testClearingASessionLeavesOthersAlone() throws {
        try sandbox.write("[mine]\na = 1\n", to: "aws/credentials")
        try sandbox.activate("111111111111", profile: "a")
        try sandbox.activate("222222222222", profile: "b", session: "Other")
        try sandbox.activate("333333333333", profile: "c")
        try store.credentials.clearSession("Elva")
        XCTAssertEqual(try store.activeCredentials().map(\.profileName), ["b"])
        XCTAssertEqual(try CredentialsFile.listProfiles(awsDir: sandbox.paths.awsDir), ["mine", "b"])
        XCTAssertNil(try store.currentSelection())
    }

    func testNothingChangesWhenASwitchFails() throws {
        try sandbox.activate("111111111111")
        try sandbox.write(#"{"Elva":{"1":"x"}}"#, to: "data/storage/preference/last-profiles.json")
        let files = [statePath, "aws/credentials", "data/storage/preference/last-profiles.json",
                     "data/storage/preference/last-selected.json", "data/storage/preference/last-accounts.json"]
        let before = try files.map(sandbox.text)

        XCTAssertThrowsError(try sandbox.activate("222222222222") { throw TestFailure() })
        XCTAssertThrowsError(try sandbox.activate("222222222222", expiresIn: -1))
        XCTAssertEqual(try files.map(sandbox.text), before)

        // The state is committed last, so this rolls the other files back.
        try sandbox.withReadOnly("data/storage/credentials") {
            XCTAssertThrowsError(try sandbox.activate("222222222222"))
        }
        XCTAssertEqual(try files.map(sandbox.text), before)
        XCTAssertEqual(sandbox.strayFiles(), [])
    }

    func testConfiguredNameBeatsTheFallback() throws {
        try sandbox.write(#"{"Elva":{"prod":{"Admin":"legacy.name"}}}"#,
                          to: "data/storage/preference/profile-names.json")
        func set(role: String, fallback: String?) throws -> ActiveCredential {
            try store.credentials.set(.init(credentials: sandbox.credentials(), sessionName: "Elva",
                                            accountId: "1", accountName: "prod", roleName: role,
                                            fallbackProfile: fallback), validate: {})
        }
        XCTAssertEqual(try set(role: "Admin", fallback: "session").profileName, "legacy.name")
        XCTAssertEqual(try set(role: "Other", fallback: "session").profileName, "session")
        let plain = try set(role: "Other", fallback: nil)
        XCTAssertEqual(plain.profileName, "default")
        XCTAssertTrue(plain.isDefault)
    }

    func testRefusesAnAwsDirectoryInsideItsOwnStorage() throws {
        let store = CredentialStore(storageDir: sandbox.paths.storageDir.path,
                                    awsDir: sandbox.paths.storageDir.appending(path: "token").path)
        XCTAssertThrowsError(try store.set(.init(credentials: sandbox.credentials(), sessionName: "Elva",
                                                 accountId: "1", accountName: "prod", roleName: "Admin"),
                                           validate: {}))
    }
}

final class RoleTests: XCTestCase {
    func testDefaultRole() {
        XCTAssertEqual(defaultRole(of: ["ReadOnlyAccess", "Dev", "PowerUser", "Admin"], preferred: nil), "Admin")
        XCTAssertEqual(defaultRole(of: ["ReadOnlyAccess", "B", "A"], preferred: "Gone"), "B")
        XCTAssertEqual(defaultRole(of: ["Admin", "Dev"], preferred: "Dev"), "Dev")
        XCTAssertNil(defaultRole(of: [], preferred: "Dev"))
    }

    func testSuggestedProfileName() throws {
        func suggest(_ name: String, _ role: String) -> String {
            suggestedProfileName(accountName: name, accountId: "123456789012", role: role)
        }
        XCTAssertEqual(suggest("Acme  Prod (EU)", "AWSAdministratorAccess"), "acme-prod-eu-awsadministratoraccess")
        XCTAssertEqual(suggest("Väst", "Läs_bara"), "v-st-l-s-bara")
        XCTAssertEqual(suggest("—", "+"), "123456789012-role")
        let long = suggest(String(repeating: "a-", count: 100), String(repeating: "r", count: 80))
        XCTAssertEqual(long, String(repeating: "a-", count: 31) + "a-" + String(repeating: "r", count: 64))
        try AwseshValidation.accessSetAlias(long)
        XCTAssertLessThanOrEqual(suggest(String(repeating: "a", count: 300), "x").count, 128)
    }

    func testValidators() {
        for name in ["dev", "A_b-9", "default", String(repeating: "x", count: 128)] {
            XCTAssertNoThrow(try AwseshValidation.profileName(name))
        }
        for name in ["", "a.b", "a b", "å", "dev\n", String(repeating: "x", count: 129)] {
            XCTAssertThrowsError(try AwseshValidation.profileName(name))
            XCTAssertThrowsError(try AwseshValidation.accessSetName(name))
        }
        for alias in ["default", "DEFAULT", "__proto__"] {
            XCTAssertThrowsError(try AwseshValidation.accessSetAlias(alias))
        }
        XCTAssertThrowsError(try AwseshValidation.accessSetName("Team"))
        for region in ["us-gov-west-1", "eusc-de-east-1"] {
            XCTAssertNoThrow(try AwseshValidation.region(region))
        }
        for region in ["", "e-east-1", "us-east", "us-east-1 ", "US-EAST-1"] {
            XCTAssertThrowsError(try AwseshValidation.region(region))
        }
        XCTAssertNoThrow(try AwseshValidation.startUrl("https://x.awsapps.com/start"))
        for url in ["http://x.awsapps.com", "https://me:pw@x.awsapps.com", "x", "https://"] {
            XCTAssertThrowsError(try AwseshValidation.startUrl(url), url)
        }
    }
}
