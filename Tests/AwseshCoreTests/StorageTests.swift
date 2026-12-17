import Foundation
import XCTest
@testable import AwseshCore

/// SHA-256 of "Elva".
private let elvaHash = "e5cf2f41811e75178f24d3f3c8e548d71c25d90f9e8127dc971967b811555bfa"

final class RoleScopeTests: XCTestCase {
    // Vectors from python3: sha256(json.dumps([...], separators=(",", ":"), ensure_ascii=False)).
    let session = SSOSession(name: "Acme", startUrl: "https://acme.awsapps.com/start",
                             ssoRegion: "eu-north-1", defaultRegion: "eu-west-1")

    func testScopeWithSignInId() {
        let token = TokenCache(token: "t", expiresAt: Date(), startUrl: session.startUrl,
                               signInId: "0b6f3c1e-5a52-4f0e-9d0a-2f9f3f1f7a11")
        XCTAssertEqual(token.roleScope(for: session),
                       "e67a5775de2c0dd60cf7960621e8899e4c26a7ef917722dc28289a729305e330")
    }

    /// Tokens from before sign-in IDs are identified by token and expiration.
    func testScopeWithoutSignInIdEscapesLikeSerde() throws {
        let token = TokenCache(token: "tok/å\"\\\n\u{1}\u{7f}",
                               expiresAt: try XCTUnwrap(AwseshTime.date("2027-01-02T03:04:05.678Z")),
                               startUrl: session.startUrl)
        XCTAssertEqual(token.roleScope(for: session),
                       "cba1f6103930ad8706be9d9428ec79c6c4d4c8d55d6485dff1f86f3a57733106")
    }
}

final class TimeTests: XCTestCase {
    func testMillisecondsSurviveARoundTrip() throws {
        for millisecond in stride(from: 0, through: 999, by: 7) {
            let text = String(format: "2027-03-04T05:06:07.%03dZ", millisecond)
            XCTAssertEqual(AwseshTime.string(try XCTUnwrap(AwseshTime.date(text))), text)
        }
    }

    func testReadsOtherPrecisionsAndOffsets() throws {
        let expected = try XCTUnwrap(AwseshTime.date("2027-03-04T05:06:07Z"))
        XCTAssertEqual(AwseshTime.date("2027-03-04T06:06:07+01:00"), expected)
        XCTAssertEqual(AwseshTime.date("2027-03-04T05:06:07.123456Z").map(AwseshTime.string),
                       "2027-03-04T05:06:07.123Z")
        XCTAssertNil(AwseshTime.date("soon"))
    }
}

final class SessionStorageTests: XCTestCase {
    var sandbox: Sandbox!
    var store: AwseshStore { sandbox.store }
    override func setUpWithError() throws { sandbox = try Sandbox() }

    func session(_ name: String, region: String = "eu-north-1", extra: String = "") -> String {
        #"{"name":"\#(name)","startUrl":"https://x.awsapps.com/start","ssoRegion":"eu-north-1","defaultRegion":"\#(region)"\#(extra)}"#
    }

    func testListsBothLayoutsRecursivelyWithIndexedFilesWinning() throws {
        try sandbox.write(session("Elva", region: "legacy-1"), to: "config/sessions/Elva.json")
        try sandbox.write(session("Elva", region: "eu-west-1"), to: "config/sessions/by-name/\(elvaHash).json")
        try sandbox.write(session("Beta"), to: "config/sessions/nested/deeper/whatever.json")
        try sandbox.write(session("Acme"), to: "config/sessions/Acme.json")
        try sandbox.write("not json", to: "config/sessions/notes.txt")

        XCTAssertEqual(try store.listSessions().map(\.name), ["Acme", "Beta", "Elva"])
        XCTAssertEqual(try store.listSessions().last?.defaultRegion, "eu-west-1")
        XCTAssertEqual(try store.session(named: "Elva")?.defaultRegion, "eu-west-1")
        XCTAssertEqual(try store.session(named: "Acme")?.name, "Acme")
    }

    func testReadingCreatesNothing() throws {
        XCTAssertEqual(try store.listSessions(), [])
        XCTAssertNil(try store.currentSelection())
        XCTAssertEqual(try store.activeCredentials(), [])
        XCTAssertFalse(sandbox.exists(""))
    }

    func testSavingMigratesTheLegacySessionAndItsCache() throws {
        try sandbox.write(session("Elva", extra: #","isChina":true,"note":"keep""#),
                          to: "config/sessions/Elva.json")
        // Older sesh-bar versions wrote fractional milliseconds, which awsesh rejects.
        try sandbox.write(#"{"accounts":[{"accountId":"1","name":"prod"}],"lastUpdated":1765000000000.25}"#,
                          to: "data/storage/accounts/Elva.json")
        XCTAssertEqual(try store.accountCache(sessionName: "Elva")?.accounts.first?.rolesLoaded, false)

        try store.saveSession(SSOSession(name: "Elva", startUrl: "https://y.awsapps.com/start",
                                         ssoRegion: "eu-north-1", defaultRegion: "eu-west-1"))

        XCTAssertFalse(sandbox.exists("config/sessions/Elva.json"))
        let saved = try XCTUnwrap(sandbox.json("config/sessions/by-name/\(elvaHash).json").object)
        XCTAssertEqual(saved["startUrl"], .string("https://y.awsapps.com/start"))
        XCTAssertEqual(saved["isChina"], .bool(true))
        XCTAssertEqual(saved["note"], .string("keep"))
        let cache = try XCTUnwrap(sandbox.json("data/storage/accounts/by-name/\(elvaHash).json").object)
        XCTAssertEqual(cache["lastUpdated"], .integer(1_765_000_000_000))
        XCTAssertEqual(try store.accountCache(sessionName: "Elva")?.accounts.map(\.name), ["prod"])
        XCTAssertEqual(try sandbox.permissions("config/sessions/by-name/\(elvaHash).json"), 0o600)
        XCTAssertEqual(sandbox.strayFiles(), [])
    }

    func testMigrationKeepsAnExistingIndexedCache() throws {
        try sandbox.write(session("Elva"), to: "config/sessions/Elva.json")
        try sandbox.write(#"{"accounts":[],"lastUpdated":1}"#, to: "data/storage/accounts/Elva.json")
        try sandbox.write(#"{"accounts":[],"lastUpdated":2}"#,
                          to: "data/storage/accounts/by-name/\(elvaHash).json")
        try store.saveSession(try XCTUnwrap(store.session(named: "Elva")))
        XCTAssertEqual(try store.accountCache(sessionName: "Elva")?.lastUpdated, 2)
    }

    func testRemovalDeletesBothLayouts() throws {
        try sandbox.write(session("Elva"), to: "config/sessions/Elva.json")
        try sandbox.write(session("Elva"), to: "config/sessions/by-name/\(elvaHash).json")
        try store.removeSession(named: "Elva")
        XCTAssertEqual(try store.listSessions(), [])
        XCTAssertFalse(sandbox.exists("config/sessions/Elva.json"))
    }

    /// Names that can't be file names only exist in the indexed layout.
    func testNamesThatAreNotFileNames() throws {
        for name in ["Acme / Väst", "../../escape", String(repeating: "long", count: 100)] {
            try store.saveSession(SSOSession(name: name, startUrl: "https://x.awsapps.com/start",
                                             ssoRegion: "eu-north-1", defaultRegion: "eu-north-1"))
            XCTAssertEqual(try store.session(named: name)?.name, name)
        }
        XCTAssertTrue(sandbox.exists(
            "config/sessions/by-name/b0bbb7d219d4455973f90c5810abe1b9b729ee96c75b056844b0b78161082a88.json"))
        XCTAssertThrowsError(try store.saveSession(SSOSession(name: " \n", startUrl: "https://x",
                                                              ssoRegion: "", defaultRegion: "")))
    }

    func testRejectsMismatchedRecordsAndSymlinks() throws {
        try sandbox.write(session("Other"), to: "config/sessions/by-name/\(elvaHash).json")
        XCTAssertThrowsError(try store.session(named: "Elva"))

        try sandbox.write(session("Linked"), to: "elsewhere.json")
        try FileManager.default.createSymbolicLink(at: sandbox.url("config/sessions/Linked.json"),
                                                   withDestinationURL: sandbox.url("elsewhere.json"))
        XCTAssertThrowsError(try store.session(named: "Linked"))
    }

    func testEverySignInGetsItsOwnId() throws {
        let cache = TokenCache(token: "same", expiresAt: Date().addingTimeInterval(60), startUrl: "https://x")
        let first = try store.saveToken(cache)
        let second = try store.saveToken(cache)
        XCTAssertNotNil(first.signInId)
        XCTAssertNotEqual(first.signInId, second.signInId)
        XCTAssertEqual(try store.token(startUrl: "https://x")?.signInId, second.signInId)

        // Only the sign-in AWS rejected may be dropped.
        try store.removeToken(rejected: first)
        XCTAssertNotNil(try store.token(startUrl: "https://x"))
        try store.removeToken(rejected: try XCTUnwrap(store.token(startUrl: "https://x")))
        XCTAssertNil(try store.token(startUrl: "https://x"))
    }

    func testPreferencesKeepUnknownDataAndPruneEmptyMaps() throws {
        try sandbox.write(#"""
        {"Elva":{"prod":{"Admin":"prod-admin"}},"Other":{"x":{"y":"z"},"future":[1,2.5,null]},"version":3}
        """#, to: "data/storage/preference/profile-names.json")
        try store.saveProfileName("prod-ro", sessionName: "Elva", accountName: "prod", roleName: "ReadOnly")
        XCTAssertEqual(try store.profileNames(sessionName: "Elva", accountName: "prod"),
                       ["Admin": "prod-admin", "ReadOnly": "prod-ro"])
        try store.removeProfileName(sessionName: "Elva", accountName: "prod", roleName: "ReadOnly")
        try store.removeProfileName(sessionName: "Elva", accountName: "prod", roleName: "Admin")
        XCTAssertEqual(try sandbox.json("data/storage/preference/profile-names.json"), .object([
            "Other": .object(["x": .object(["y": .string("z")]),
                              "future": .array([.integer(1), .number(2.5), .null])]),
            "version": .integer(3),
        ]))
    }
}

final class LockTests: XCTestCase {
    /// Hold a lock the way another process would, on its own descriptor, and
    /// check that `operation` waits for it.
    private func assertWaits(for relative: String, in sandbox: Sandbox, line: UInt = #line,
                             _ operation: @escaping @Sendable () throws -> Void) throws {
        let path = sandbox.url(relative).path
        try FileManager.default.createDirectory(atPath: Files.parent(path), withIntermediateDirectories: true)
        let descriptor = open(path, O_RDWR | O_CREAT, 0o600)
        XCTAssertGreaterThanOrEqual(descriptor, 0, line: line)
        XCTAssertEqual(flock(descriptor, LOCK_EX), 0, line: line)
        let finished = expectation(description: relative)
        let early = expectation(description: "\(relative) ignored")
        early.isInverted = true
        Thread.detachNewThread {
            do { try operation() } catch { XCTFail("\(error)", line: line) }
            early.fulfill()
            finished.fulfill()
        }
        wait(for: [early], timeout: 0.15)
        close(descriptor)
        wait(for: [finished], timeout: 5)
    }

    func testWritersTakeTheLocksAwseshTakes() throws {
        let sandbox = try Sandbox()
        let store = sandbox.store
        try sandbox.addSession("Elva")
        for lock in ["config/sessions/.sesh.lock", "data/storage/.sesh.lock"] {
            try assertWaits(for: lock, in: sandbox) {
                try store.savePreferredRole(lock, sessionName: "Elva", accountId: "1")
            }
        }
        for lock in ["data/storage/credentials/.active.json.sesh.lock", "data/storage/.sesh.lock",
                     "aws/.credentials.sesh.lock"] {
            try assertWaits(for: lock, in: sandbox) { try sandbox.activate("111111111111") }
        }
        try assertWaits(for: "config/profile-groups/.access-sets.lock", in: sandbox) {
            try store.accessSets.save(AccessSetDefinition(name: "team", profiles: []), original: nil)
        }
    }

    func testGivesUpOnAStuckLock() throws {
        let sandbox = try Sandbox()
        try sandbox.write("", to: "lock")
        let path = sandbox.url("lock").path
        try Files.withLock(path) {
            XCTAssertThrowsError(try Files.withLock(path, timeout: 0.05) {}) {
                XCTAssertEqual($0 as? AwseshStorageError, .busy(path: path))
            }
        }
        try Files.withLock(path, timeout: 0.05) {}
    }

    func testConcurrentWritersLoseNothing() throws {
        let sandbox = try Sandbox()
        DispatchQueue.concurrentPerform(iterations: 24) { index in
            do {
                try sandbox.store.savePreferredRole("Admin", sessionName: "Elva", accountId: "\(index)")
                try sandbox.activate(String(format: "%012d", index), profile: "p\(index)")
            } catch { XCTFail("\(error)") }
        }
        XCTAssertEqual(try sandbox.store.preferredRoles(sessionName: "Elva").count, 24)
        XCTAssertEqual(try sandbox.store.activeCredentials().count, 24)
        XCTAssertEqual(try CredentialsFile.listProfiles(awsDir: sandbox.paths.awsDir).count, 24)
    }
}
