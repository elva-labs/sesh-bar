import Foundation

public struct SSOLoginInfo: Sendable {
    public let verificationUri: String
    public let verificationUriComplete: String
    public let userCode: String
    public let deviceCode: String
    /// Seconds between CreateToken polls, as instructed by the service.
    public let interval: Int
    public let clientId: String
    public let clientSecret: String
    public let expiresAt: Date
    public let startUrl: String
}

public struct TokenResult: Sendable {
    public let token: String
    public let expiresAt: Date
}

/// True when AWS rejected the cached SSO token (revoked server-side, e.g.
/// signed out of the organization) — the local cache is then worthless.
public func isTokenRejection(_ error: Error) -> Bool {
    if case SSOServiceError.tokenRejected = error { return true }
    return (error as? SSORequestError)?.isTokenRejection ?? false
}

public enum SSOServiceError: LocalizedError {
    case deviceCodeExpired
    /// For providers other than `SSOService` to report a rejected SSO token.
    case tokenRejected
    case missingField(String)
    /// AWS reported success, but the body wasn't a JSON object.
    case unreadableResponse
    case noCredentials(accountId: String, roleName: String)

    public var errorDescription: String? {
        switch self {
        case .deviceCodeExpired:
            return "Device code expired — please try signing in again."
        case .tokenRejected:
            return "AWS rejected the sign-in."
        case .missingField(let name):
            return "AWS response was missing \(name)."
        case .unreadableResponse:
            return "AWS sent a response that couldn't be read."
        case .noCredentials(let accountId, let roleName):
            return "No credentials returned for \(accountId)/\(roleName)."
        }
    }
}

/// AWS SSO / SSO-OIDC operations, mirroring `@awsesh/core`'s AWSClient:
/// public-client device-code flow (registered as "awsesh", so AWS-side
/// grants look identical across the CLI, the Glaze app, and this app),
/// paginated account/role listing, and role-credential fetch.
public struct SSOService: Sendable {
    public var region: String { client.region }
    private let client: SSOClient

    public init(region: String) {
        self.init(client: SSOClient(region: region))
    }

    init(client: SSOClient) {
        self.client = client
    }

    // MARK: - Device-code login

    public func startLogin(startUrl: String) async throws -> SSOLoginInfo {
        let registration = try await client.post("/client/register", [
            "clientName": "awsesh", "clientType": "public",
        ])
        guard let clientId = registration["clientId"]?.string,
              let clientSecret = registration["clientSecret"]?.string else {
            throw SSOServiceError.missingField("client registration")
        }
        let device = try await client.post("/device_authorization", [
            "clientId": clientId, "clientSecret": clientSecret, "startUrl": startUrl,
        ])
        return SSOLoginInfo(
            verificationUri: device["verificationUri"]?.string ?? "",
            verificationUriComplete: device["verificationUriComplete"]?.string ?? "",
            userCode: device["userCode"]?.string ?? "",
            deviceCode: device["deviceCode"]?.string ?? "",
            interval: Self.seconds(device["interval"], default: 5),
            clientId: clientId,
            clientSecret: clientSecret,
            expiresAt: Date().addingTimeInterval(TimeInterval(Self.seconds(device["expiresIn"], default: 600))),
            startUrl: startUrl)
    }

    /// One poll. Returns nil while the user hasn't finished the browser flow
    /// yet (authorization pending / slow down), a token once approved, and
    /// throws when the device code has expired. A poll that AWS fails to
    /// answer is repeated no sooner than the next one would have been.
    public func pollForToken(_ info: SSOLoginInfo) async throws -> TokenResult? {
        do {
            let response = try await client.post("/token", [
                "clientId": info.clientId,
                "clientSecret": info.clientSecret,
                "deviceCode": info.deviceCode,
                "grantType": "urn:ietf:params:oauth:grant-type:device_code",
            ], backoff: { _ in TimeInterval(info.interval) })
            guard let token = response["accessToken"]?.string else { return nil }
            let expiresIn = Self.seconds(response["expiresIn"], default: 28800)
            return TokenResult(token: token, expiresAt: Date().addingTimeInterval(TimeInterval(expiresIn)))
        } catch let error as SSORequestError {
            if error.isOIDC("AuthorizationPendingException", "authorization_pending")
                || error.isOIDC("SlowDownException", "slow_down") { return nil }
            if error.isOIDC("ExpiredTokenException", "expired_token") { throw SSOServiceError.deviceCodeExpired }
            throw error
        }
    }

    /// AWS leaves out a duration it has no value for; 0 means the same.
    private static func seconds(_ value: JSONValue?, default fallback: Int) -> Int {
        guard let seconds = value?.int, seconds > 0 else { return fallback }
        return seconds
    }

    // MARK: - Accounts & roles

    public func listAccounts(token: String) async throws -> [Account] {
        try await pages(of: "accountList", at: "/assignment/accounts", token: token)
            .map { Account(accountId: $0["accountId"]?.string ?? "",
                           name: $0["accountName"]?.string ?? "",
                           roles: [], rolesLoaded: false) }
            .sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
    }

    public func listRoles(token: String, accountId: String) async throws -> [String] {
        try await pages(of: "roleList", at: "/assignment/roles", token: token, accountId: accountId)
            .compactMap { $0["roleName"]?.string }
            .sorted()
    }

    /// The items of every page of a list.
    private func pages(of list: String, at path: String, token: String,
                       accountId: String? = nil) async throws -> [JSONObject] {
        var items: [JSONObject] = []
        var nextToken: String? = nil
        repeat {
            let page = try await client.get(path, token: token, ["account_id": accountId, "next_token": nextToken])
            items += page[list]?.array?.compactMap(\.object) ?? []
            nextToken = page["nextToken"]?.string
        } while nextToken?.isEmpty == false
        return items
    }

    public func getCredentials(token: String, accountId: String, roleName: String) async throws -> RoleCredentials {
        let response = try await client.get("/federation/credentials", token: token,
                                            ["account_id": accountId, "role_name": roleName])
        guard let credentials = response["roleCredentials"]?.object else {
            throw SSOServiceError.noCredentials(accountId: accountId, roleName: roleName)
        }
        return RoleCredentials(
            accessKeyId: credentials["accessKeyId"]?.string ?? "",
            secretAccessKey: credentials["secretAccessKey"]?.string ?? "",
            sessionToken: credentials["sessionToken"]?.string ?? "",
            // Milliseconds, unlike every other time in these APIs.
            expiration: Date(timeIntervalSince1970: TimeInterval(credentials["expiration"]?.int ?? 0) / 1000))
    }

    // MARK: - Portal URLs (pure)

    public static func dashboardURL(startUrl: String) -> String {
        "\(portalBase(startUrl))/start/#/?tab=accounts"
    }

    public static func accountURL(startUrl: String, accountId: String, roleName: String) -> String {
        "\(portalBase(startUrl))/start/#/console?account_id=\(accountId)&role_name=\(roleName)"
    }

    private static func portalBase(_ startUrl: String) -> String {
        var base = startUrl
        if base.hasSuffix("/") { base.removeLast() }
        if base.hasSuffix("/start") { base.removeLast("/start".count) }
        return base
    }
}
