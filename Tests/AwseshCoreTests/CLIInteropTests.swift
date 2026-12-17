import Foundation
import XCTest
@testable import AwseshCore

/// Opt-in: checks that an installed awsesh CLI understands the files written
/// here, in a temporary home with made-up sessions and credentials. Runs only
/// commands that list local state.
///   AWSESH_BIN=/opt/homebrew/bin/sesh swift test --filter CLIInteropTests
final class CLIInteropTests: XCTestCase {
    var binary: String!
    var home: URL!

    override func setUpWithError() throws {
        binary = ProcessInfo.processInfo.environment["AWSESH_BIN"]
        try XCTSkipIf(binary == nil)
        home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    func run(_ arguments: String...) throws -> String {
        let process = Process()
        process.executableURL = URL(filePath: binary)
        process.arguments = arguments
        process.currentDirectoryURL = home
        process.environment = [
            "HOME": home.path, "PATH": "/usr/bin:/bin", "TMPDIR": NSTemporaryDirectory(),
            "XDG_CONFIG_HOME": home.appending(path: ".config").path,
            "XDG_DATA_HOME": home.appending(path: ".local/share").path,
            "XDG_CACHE_HOME": home.appending(path: ".cache").path,
            "XDG_STATE_HOME": home.appending(path: ".local/state").path,
            "XDG_RUNTIME_DIR": home.appending(path: ".run").path,
        ]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "\(arguments): \(output)")
        return output
    }

    func testCLIReadsWhatWeWrite() async throws {
        let paths = AwseshPaths(configDir: home.appending(path: ".config/awsesh"),
                                dataDir: home.appending(path: ".local/share/awsesh"),
                                awsDir: home.appending(path: ".aws"))
        let store = AwseshStore(paths: paths)
        let sso = FakeSSO()
        sso.accounts = [Account(accountId: "111111111111", name: "Interop Prod", roles: ["Admin"], rolesLoaded: true),
                        Account(accountId: "222222222222", name: "Interop Dev", roles: ["Dev"], rolesLoaded: true)]
        let service = AwseshService(store: store, starred: StarredStore(directory: home.appending(path: "app")),
                                    sessionProfiles: SessionProfileStore(directory: home.appending(path: "app")),
                                    providerFactory: { _ in sso })
        try service.saveSession(SSOSession(name: "Interop", startUrl: "https://interop.invalid/start",
                                           ssoRegion: "eu-north-1", defaultRegion: "eu-north-1"))
        try store.saveToken(TokenCache(token: "made-up", expiresAt: Date().addingTimeInterval(3600),
                                       startUrl: "https://interop.invalid/start"))
        _ = try await service.refreshAccounts(session: "Interop")
        try service.saveAccessSet(name: "interop-set", members: [
            AccessSetMember(alias: "set-prod", sessionName: "Interop", accountId: "111111111111", roleName: "Admin"),
            AccessSetMember(alias: "set-dev", sessionName: "Interop", accountId: "222222222222", roleName: "Dev"),
        ])
        try await service.assumeAccessSet(named: "interop-set")

        XCTAssertTrue(try run("sessions").contains("https://interop.invalid/start"))
        let credentials = try run("credentials")
        XCTAssertTrue(credentials.contains("set-prod") && credentials.contains("set-dev"), credentials)
        XCTAssertTrue(try run("access-set", "list", "--json").contains("\"interop-set\""))
        let set = try json(run("whoami", "--json"))
        XCTAssertEqual(set["accessSet"], .string("interop-set"))

        // An ordinary switch becomes the current selection and keeps the set's profiles.
        try await service.setCredentials(session: "Interop", account: "Interop Prod")
        let single = try json(run("whoami", "--json"))
        XCTAssertEqual(single["accountName"], .string("Interop Prod"))
        XCTAssertEqual(single["profileName"], .string("default"))
        XCTAssertEqual(try service.current().count, 3)
    }

    private func json(_ output: String) throws -> JSONObject {
        try JSONDecoder().decode(JSONObject.self, from: Data(output.utf8))
    }
}
