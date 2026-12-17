import Foundation
import XCTest
@testable import AwseshCore

/// awsesh's directories under a temporary root, with raw access to the files.
struct Sandbox {
    let root: URL
    let paths: AwseshPaths
    let store: AwseshStore

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        paths = AwseshPaths(configDir: root.appending(path: "config"),
                            dataDir: root.appending(path: "data"),
                            awsDir: root.appending(path: "aws"))
        store = AwseshStore(paths: paths)
    }

    func service(_ sso: FakeSSO) -> AwseshService {
        AwseshService(store: store, starred: StarredStore(directory: root.appending(path: "app")),
                      sessionProfiles: SessionProfileStore(directory: root.appending(path: "app")),
                      providerFactory: { _ in sso })
    }

    func url(_ relative: String) -> URL { root.appending(path: relative) }

    func write(_ contents: String, to relative: String) throws {
        let url = url(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: url)
    }

    func text(_ relative: String) throws -> String {
        String(decoding: try Data(contentsOf: url(relative)), as: UTF8.self)
    }

    func json(_ relative: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url(relative)))
    }

    func exists(_ relative: String) -> Bool { FileManager.default.fileExists(atPath: url(relative).path) }

    func permissions(_ relative: String) throws -> Int? {
        try FileManager.default.attributesOfItem(atPath: url(relative).path)[.posixPermissions] as? Int
    }

    /// Nothing may be left behind by staging, whether a change succeeds or not.
    func strayFiles() -> [String] {
        (FileManager.default.enumerator(atPath: root.path)?.allObjects as? [String] ?? [])
            .filter { $0.contains(".sesh-tmp-") }
    }

    /// Fail every write into a directory while `body` runs.
    func withReadOnly(_ relative: String, _ body: () throws -> Void) throws {
        let path = url(relative).path
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path) }
        try body()
    }

    func addSession(_ name: String, region: String = "eu-north-1", signedIn: Bool = true) throws {
        let startUrl = "https://\(name.lowercased()).awsapps.com/start"
        try store.saveSession(SSOSession(name: name, startUrl: startUrl, ssoRegion: "eu-north-1",
                                         defaultRegion: region))
        if signedIn { try signIn(name) }
    }

    @discardableResult
    func signIn(_ name: String) throws -> String {
        let session = try XCTUnwrap(store.session(named: name))
        return try store.saveToken(TokenCache(token: "tok-\(name)", expiresAt: Date().addingTimeInterval(3600),
                                              startUrl: session.startUrl)).roleScope(for: session)
    }

    func credentials(_ id: String = "AKIA", expiresIn: TimeInterval = 3600) -> RoleCredentials {
        RoleCredentials(accessKeyId: id, secretAccessKey: "secret", sessionToken: "session",
                        expiration: Date().addingTimeInterval(expiresIn))
    }

    /// Switch without a network call.
    @discardableResult
    func activate(_ accountId: String, role: String = "Admin", profile: String? = nil,
                  session: String = "Elva", expiresIn: TimeInterval = 3600,
                  validate: () throws -> Void = {}) throws -> ActiveCredential {
        try store.credentials.set(.init(
            credentials: credentials("AKIA\(accountId)", expiresIn: expiresIn), sessionName: session,
            accountId: accountId, accountName: "account-\(accountId)", roleName: role,
            region: "eu-north-1", profileName: profile), validate: validate)
    }
}

/// An SSO provider that records its calls and fails where told to.
final class FakeSSO: SSOProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []

    var accounts: [Account] = []
    var roles: [String: [String]] = [:]
    /// Keyed like `calls`, for example `roles 111111111111`.
    var failures: [String: Error] = [:]
    var expiresIn: TimeInterval = 3600
    /// Runs before a call returns, for changes made while a request is under way.
    var during: [String: () throws -> Void] = [:]

    var calls: [String] { lock.withLock { recorded } }
    func resetCalls() { lock.withLock { recorded = [] } }

    private func record(_ call: String) throws {
        lock.withLock { recorded.append(call) }
        try during[call]?()
        if let failure = failures[call] { throw failure }
    }

    func startLogin(startUrl: String) async throws -> SSOLoginInfo { fatalError("not used") }
    func pollForToken(_ info: SSOLoginInfo) async throws -> TokenResult? { nil }

    func listAccounts(token: String) async throws -> [Account] {
        try record("accounts \(token)")
        return accounts
    }

    func listRoles(token: String, accountId: String) async throws -> [String] {
        try record("roles \(accountId)")
        return roles[accountId] ?? []
    }

    func getCredentials(token: String, accountId: String, roleName: String) async throws -> RoleCredentials {
        try record("credentials \(accountId) \(roleName)")
        return RoleCredentials(accessKeyId: "AKIA\(accountId)", secretAccessKey: "secret",
                               sessionToken: "session", expiration: Date().addingTimeInterval(expiresIn))
    }
}

struct TestFailure: LocalizedError, Equatable {
    var errorDescription: String? { "test failure" }
}

func assertThrows<T>(_ message: String, file: StaticString = #filePath, line: UInt = #line,
                     _ body: () async throws -> T) async {
    do {
        _ = try await body()
        XCTFail("expected an error containing \"\(message)\"", file: file, line: line)
    } catch {
        XCTAssertTrue(error.localizedDescription.contains(message),
                      "\(error.localizedDescription) doesn't contain \"\(message)\"", file: file, line: line)
    }
}
