import Foundation
import XCTest
@testable import AwseshCore

private let account = "111111111111"
private let startUrl = "https://elva.awsapps.com/start"

private let registration = StubAWS.Reply.ok(
    #"{"clientId":"client","clientSecret":"client-secret","clientIdIssuedAt":1,"clientSecretExpiresAt":2}"#)
private let device = StubAWS.Reply.ok("""
    {"deviceCode":"device-code","userCode":"ABCD-EFGH","expiresIn":900,"interval":1,
     "verificationUri":"https://device.sso","verificationUriComplete":"https://device.sso/?user_code=ABCD-EFGH"}
    """)
private let pending = StubAWS.Reply.oidc("AuthorizationPendingException", "authorization_pending")
private let approved = StubAWS.Reply.ok(#"{"accessToken":"sso-token","expiresIn":3600,"tokenType":"Bearer"}"#)
private let serverError = StubAWS.Reply.oidc("InternalServerException", "server_error", status: 500)

private let login = SSOLoginInfo(
    verificationUri: "", verificationUriComplete: "", userCode: "", deviceCode: "device-code", interval: 7,
    clientId: "client", clientSecret: "client-secret", expiresAt: Date().addingTimeInterval(600), startUrl: startUrl)

private func failure<T>(file: StaticString = #filePath, line: UInt = #line,
                        _ body: () async throws -> T) async -> Error? {
    do {
        _ = try await body()
        XCTFail("expected an error", file: file, line: line)
        return nil
    } catch {
        return error
    }
}

/// `XCTUnwrap` whose argument may await.
private func unwrapped<T>(_ value: T?, file: StaticString = #filePath, line: UInt = #line) throws -> T {
    try XCTUnwrap(value, file: file, line: line)
}

private func assertSeconds(_ date: Date?, _ expected: TimeInterval, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertEqual(date?.timeIntervalSinceNow ?? 0, expected, accuracy: 10, file: file, line: line)
}

final class SSOLoginTests: XCTestCase {
    func testStartLoginRegistersThenAuthorizesTheDevice() async throws {
        let aws = StubAWS(registration, device)
        let info = try await aws.service().startLogin(startUrl: startUrl)

        XCTAssertEqual(aws.requests.map(\.method), ["POST", "POST"])
        XCTAssertEqual(aws.requests.map(\.url), ["https://oidc.eu-north-1.amazonaws.com/client/register",
                                                 "https://oidc.eu-north-1.amazonaws.com/device_authorization"])
        XCTAssertEqual(aws.requests.map { $0.header("Content-Type") }, ["application/json", "application/json"])
        XCTAssertEqual(try aws.requests[0].json(), ["clientName": .string("awsesh"), "clientType": .string("public")])
        XCTAssertEqual(try aws.requests[1].json(), ["clientId": .string("client"), "clientSecret": .string("client-secret"),
                                                    "startUrl": .string(startUrl)])
        XCTAssertEqual(info.deviceCode, "device-code")
        XCTAssertEqual(info.userCode, "ABCD-EFGH")
        XCTAssertEqual(info.verificationUri, "https://device.sso")
        XCTAssertEqual(info.verificationUriComplete, "https://device.sso/?user_code=ABCD-EFGH")
        XCTAssertEqual(info.interval, 1)
        XCTAssertEqual(info.clientId, "client")
        XCTAssertEqual(info.clientSecret, "client-secret")
        XCTAssertEqual(info.startUrl, startUrl)
        assertSeconds(info.expiresAt, 900)
    }

    func testMissingOrZeroDurationsGetDefaults() async throws {
        for body in [#"{"deviceCode":"d"}"#, #"{"deviceCode":"d","interval":0,"expiresIn":0}"#,
                     #"{"deviceCode":"d","interval":null,"expiresIn":"900"}"#] {
            let info = try await StubAWS(registration, .ok(body)).service().startLogin(startUrl: startUrl)
            XCTAssertEqual(info.interval, 5, body)
            assertSeconds(info.expiresAt, 600)
            XCTAssertEqual(info.userCode, "", body)
        }
    }

    func testRegistrationWithoutASecretIsAMissingField() async throws {
        let aws = StubAWS(.ok(#"{"clientId":"client"}"#))
        await assertThrows("missing client registration") { try await aws.service().startLogin(startUrl: startUrl) }
        XCTAssertEqual(aws.requests.count, 1)
    }

    func testPollSendsTheDeviceCodeGrant() async throws {
        let aws = StubAWS(approved)
        let result = try await aws.service().pollForToken(login)

        XCTAssertEqual(aws.requests[0].method, "POST")
        XCTAssertEqual(aws.requests[0].url, "https://oidc.eu-north-1.amazonaws.com/token")
        XCTAssertEqual(aws.requests[0].header("Content-Type"), "application/json")
        XCTAssertEqual(try aws.requests[0].json(), [
            "clientId": .string("client"), "clientSecret": .string("client-secret"),
            "deviceCode": .string("device-code"),
            "grantType": .string("urn:ietf:params:oauth:grant-type:device_code"),
        ])
        XCTAssertEqual(result?.token, "sso-token")
        assertSeconds(result?.expiresAt, 3600)
    }

    func testTokenWithoutALifetimeLastsEightHours() async throws {
        for body in [#"{"accessToken":"t"}"#, #"{"accessToken":"t","expiresIn":0}"#] {
            let result = try await StubAWS(.ok(body)).service().pollForToken(login)
            assertSeconds(result?.expiresAt, 28800)
        }
    }

    func testAnswerWithoutATokenKeepsPolling() async throws {
        let result = try await StubAWS(.ok("{}")).service().pollForToken(login)
        XCTAssertNil(result)
    }

    /// Named by the header, by the body's type, or by the OAuth code alone.
    func testPendingAndSlowDownKeepPollingWithoutARetry() async throws {
        for (type, code) in [("AuthorizationPendingException", "authorization_pending"), ("SlowDownException", "slow_down")] {
            for reply in [StubAWS.Reply.oidc(type, code),
                          .http(400, headers: ["X-Amzn-Errortype": "\(type):http://internal.amazon.com/coral/"], body: ""),
                          .http(400, headers: [:], body: #"{"__type":"com.amazonaws.sso.oidc#\#(type)"}"#),
                          .http(400, headers: [:], body: #"{"error":"\#(code)"}"#)] {
                let aws = StubAWS(reply)
                let result = try await aws.service().pollForToken(login)
                XCTAssertNil(result)
                XCTAssertEqual(aws.requests.count, 1)
                XCTAssertEqual(aws.waits, [])
            }
        }
    }

    func testExpiredDeviceCode() async throws {
        let aws = StubAWS(.oidc("ExpiredTokenException", "expired_token"))
        let error = await failure { try await aws.service().pollForToken(login) }
        guard case SSOServiceError.deviceCodeExpired? = error else { return XCTFail("\(String(describing: error))") }
        XCTAssertEqual(aws.requests.count, 1)
    }

    func testDeniedAccessEndsThePollWithAWSsExplanation() async throws {
        let aws = StubAWS(.oidc("AccessDeniedException", "access_denied"))
        let error = try unwrapped(await failure { try await aws.service().pollForToken(login) })
        XCTAssertTrue(isTokenRejection(error))
        XCTAssertEqual(error.localizedDescription, "About access_denied")
        XCTAssertEqual(aws.requests.count, 1)
    }

    /// AWS wants `interval` seconds between polls, retries included.
    func testFailedPollIsRepeatedAtThePollingInterval() async throws {
        let aws = StubAWS(serverError, .failure(.networkConnectionLost), pending)
        let result = try await aws.service().pollForToken(login)
        XCTAssertNil(result)
        XCTAssertEqual(aws.waits, [7, 7])
    }

    func testPollGivesUpAfterThreeServerErrors() async throws {
        let aws = StubAWS(serverError, serverError, serverError, approved)
        await assertThrows("About server_error") { try await aws.service().pollForToken(login) }
        XCTAssertEqual(aws.requests.count, 3)
        XCTAssertEqual(aws.unused, 1)
    }

    func testAnUnreadableTokenIsNotRequestedAgain() async throws {
        let aws = StubAWS(.ok("{"), approved)
        await assertThrows("couldn't be read") { try await aws.service().pollForToken(login) }
        XCTAssertEqual(aws.requests.count, 1)
    }

    func testCancellingAPollIsACancellation() async throws {
        let aws = StubAWS(.silence)
        let service = aws.service()
        let poll = Task { try await service.pollForToken(login) }
        while aws.requests.isEmpty { try await Task.sleep(nanoseconds: 1_000_000) }
        poll.cancel()
        let error = await failure { try await poll.value }
        XCTAssertTrue(error is CancellationError, "\(String(describing: error))")
    }
}

final class SSOPortalTests: XCTestCase {
    func testListAccountsFollowsPagesAndSortsByName() async throws {
        let aws = StubAWS(
            .ok(#"{"accountList":[{"accountId":"2","accountName":"Test","emailAddress":"a@b.c"}],"nextToken":"a+b/c= &d"}"#),
            .ok(#"{"accountList":[{"accountId":"1","accountName":"Prod"},{"accountId":"3"}],"nextToken":null}"#))
        let accounts = try await aws.service().listAccounts(token: "sso-token")

        XCTAssertEqual(accounts, [Account(accountId: "3", name: "", roles: [], rolesLoaded: false),
                                  Account(accountId: "1", name: "Prod", roles: [], rolesLoaded: false),
                                  Account(accountId: "2", name: "Test", roles: [], rolesLoaded: false)])
        XCTAssertEqual(aws.requests.map(\.url), [
            "https://portal.sso.eu-north-1.amazonaws.com/assignment/accounts",
            "https://portal.sso.eu-north-1.amazonaws.com/assignment/accounts?next_token=a%2Bb%2Fc%3D%20%26d",
        ])
        for request in aws.requests {
            XCTAssertEqual(request.method, "GET")
            XCTAssertEqual(request.header("x-amz-sso_bearer_token"), "sso-token")
            XCTAssertNil(request.header("Authorization"))
            XCTAssertEqual(request.body, "")
        }
    }

    func testListRolesFollowsPagesAndSorts() async throws {
        let aws = StubAWS(.ok(#"{"roleList":[{"roleName":"ReadOnly","accountId":"1"},{"accountId":"1"}],"nextToken":"n"}"#),
                          .ok(#"{"roleList":[{"roleName":"Admin"}],"nextToken":""}"#))
        let roles = try await aws.service().listRoles(token: "sso-token", accountId: account)
        XCTAssertEqual(roles, ["Admin", "ReadOnly"])
        XCTAssertEqual(aws.requests.map(\.method), ["GET", "GET"])
        XCTAssertEqual(aws.requests.map(\.url), [
            "https://portal.sso.eu-north-1.amazonaws.com/assignment/roles?account_id=\(account)",
            "https://portal.sso.eu-north-1.amazonaws.com/assignment/roles?account_id=\(account)&next_token=n",
        ])
        XCTAssertEqual(aws.requests.map { $0.header("x-amz-sso_bearer_token") }, ["sso-token", "sso-token"])
    }

    func testMissingListsAreEmpty() async throws {
        let accounts = try await StubAWS(.ok("{}")).service().listAccounts(token: "t")
        XCTAssertEqual(accounts, [])
        let roles = try await StubAWS(.ok(#"{"roleList":null}"#)).service().listRoles(token: "t", accountId: account)
        XCTAssertEqual(roles, [])
    }

    func testGetCredentials() async throws {
        let aws = StubAWS(.ok("""
            {"roleCredentials":{"accessKeyId":"AKIA","secretAccessKey":"secret/+","sessionToken":"session==",
             "expiration":1700000000500}}
            """))
        let credentials = try await aws.service().getCredentials(token: "sso-token", accountId: account,
                                                                 roleName: "a+b=c,d.e@f-g_h")
        XCTAssertEqual(credentials, RoleCredentials(accessKeyId: "AKIA", secretAccessKey: "secret/+",
                                                    sessionToken: "session==",
                                                    expiration: Date(timeIntervalSince1970: 1_700_000_000.5)))
        XCTAssertEqual(aws.requests[0].method, "GET")
        XCTAssertEqual(aws.requests[0].url, "https://portal.sso.eu-north-1.amazonaws.com/federation/credentials"
            + "?account_id=\(account)&role_name=a%2Bb%3Dc%2Cd.e%40f-g_h")
        XCTAssertEqual(aws.requests[0].header("x-amz-sso_bearer_token"), "sso-token")
    }

    func testMissingCredentials() async throws {
        await assertThrows("No credentials returned for \(account)/Admin") {
            try await StubAWS(.ok("{}")).service().getCredentials(token: "t", accountId: account, roleName: "Admin")
        }
        // A field missing further in reads as empty, and a missing expiry as long past.
        let partial = try await StubAWS(.ok(#"{"roleCredentials":{"accessKeyId":"AKIA"}}"#)).service()
            .getCredentials(token: "t", accountId: account, roleName: "Admin")
        XCTAssertEqual(partial, RoleCredentials(accessKeyId: "AKIA", secretAccessKey: "", sessionToken: "",
                                                expiration: Date(timeIntervalSince1970: 0)))
    }

    func testARejectedTokenIsRecognizedByItsType() async throws {
        for reply in [StubAWS.Reply.portal("UnauthorizedException", status: 401),
                      .http(401, headers: [:], body: #"{"__type":"com.amazonaws.switchboard.portal#UnauthorizedException"}"#),
                      .http(401, headers: ["x-amzn-errortype": "UnauthorizedException:http://x/"], body: "")] {
            let aws = StubAWS(reply)
            let error = try unwrapped(await failure { try await aws.service().listAccounts(token: "t") })
            XCTAssertTrue(isTokenRejection(error), "\(error)")
            XCTAssertEqual(aws.requests.count, 1)
        }
    }

    /// Dropping the token signs the user out, so nothing else may look like a rejection.
    func testOtherRefusalsAreNotTokenRejections() async throws {
        for reply in [StubAWS.Reply.portal("ForbiddenException", status: 403),
                      .portal("AccessDeniedException", status: 403),
                      .portal("ResourceNotFoundException", status: 404),
                      .portal("InvalidRequestException", status: 400),
                      .http(401, headers: [:], body: "<html>Sign in to the proxy</html>")] {
            let aws = StubAWS(reply)
            let error = try unwrapped(await failure {
                try await aws.service().getCredentials(token: "t", accountId: account, roleName: "Admin")
            })
            XCTAssertFalse(isTokenRejection(error), "\(error)")
            XCTAssertEqual(aws.requests.count, 1)
        }
        let client = StubAWS(.oidc("InvalidClientException", "invalid_client", status: 401))
        let error = try unwrapped(await failure { try await client.service().pollForToken(login) })
        XCTAssertFalse(isTokenRejection(error))
    }

    func testARejectedTokenSignsTheSessionOut() async throws {
        let sandbox = try Sandbox()
        try sandbox.addSession("Elva")
        let aws = StubAWS(.portal("UnauthorizedException", status: 401))
        let service = AwseshService(store: sandbox.store,
                                    starred: StarredStore(directory: sandbox.url("app")),
                                    sessionProfiles: SessionProfileStore(directory: sandbox.url("app")),
                                    providerFactory: { aws.service(region: $0) })
        let error = await failure { try await service.refreshAccounts(session: "Elva") }
        guard case AwseshServiceError.notSignedIn("Elva")? = error else { return XCTFail("\(String(describing: error))") }
        XCTAssertNil(try sandbox.store.token(startUrl: "https://elva.awsapps.com/start"))
    }
}

final class SSOTransportTests: XCTestCase {
    func testThrottlingServerErrorsAndDroppedConnectionsAreRetried() async throws {
        let transient: [StubAWS.Reply] = [
            .portal("TooManyRequestsException", status: 429), .http(429, headers: [:], body: ""),
            .http(500, headers: [:], body: "{}"), .http(502, headers: [:], body: "<html>"),
            .http(503, headers: [:], body: ""), .http(504, headers: [:], body: ""),
            .failure(.timedOut), .failure(.networkConnectionLost),
        ]
        for reply in transient {
            let aws = StubAWS(reply, reply, .ok(#"{"roleList":[{"roleName":"Admin"}]}"#))
            let roles = try await aws.service().listRoles(token: "sso-token", accountId: account)
            XCTAssertEqual(roles, ["Admin"], "\(reply)")
            XCTAssertEqual(Set(aws.requests.map(\.url)).count, 1)
            XCTAssertEqual(aws.requests.map { $0.header("x-amz-sso_bearer_token") }, Array(repeating: "sso-token", count: 3))
            XCTAssertEqual(aws.waits.count, 2)
            XCTAssertTrue((0...1).contains(aws.waits[0]) && (0...2).contains(aws.waits[1]), "\(aws.waits)")
        }
    }

    func testARetriedPostSendsItsBodyAgain() async throws {
        let aws = StubAWS(serverError, registration, serverError, device)
        _ = try await aws.service().startLogin(startUrl: startUrl)
        XCTAssertEqual(aws.requests[0].body.isEmpty, false)
        XCTAssertEqual(try aws.requests[0].json(), try aws.requests[1].json())
        XCTAssertEqual(try aws.requests[2].json(), try aws.requests[3].json())
    }

    func testGivesUpAfterThreeAttempts() async throws {
        let reply = StubAWS.Reply.portal("TooManyRequestsException", status: 429, message: "Slow down")
        let aws = StubAWS(reply, reply, reply, reply)
        await assertThrows("Slow down") { try await aws.service().listAccounts(token: "t") }
        XCTAssertEqual(aws.requests.count, 3)
    }

    func testBeingOfflineFailsAtOnce() async throws {
        let aws = StubAWS(.failure(.notConnectedToInternet))
        let error = await failure { try await aws.service().listAccounts(token: "t") }
        XCTAssertEqual((error as? URLError)?.code, .notConnectedToInternet)
        XCTAssertEqual(aws.requests.count, 1)
    }

    /// An empty list in place of an error would wipe the account cache.
    func testMalformedJSONIsAnError() async throws {
        for body in ["", "<html>", "{", "[]", "null"] {
            let aws = StubAWS(.ok(body))
            await assertThrows("couldn't be read") { try await aws.service().listAccounts(token: "t") }
            XCTAssertEqual(aws.requests.count, 1)
        }
    }

    func testRedirectsAreNotFollowed() async throws {
        let aws = StubAWS(.redirect(to: "https://elsewhere.example/"), .ok("{}"))
        await assertThrows("HTTP 307") { try await aws.service().listAccounts(token: "sso-token") }
        XCTAssertEqual(aws.requests.count, 1)
    }

    func testHostsPerPartition() async throws {
        let hosts = [
            "us-east-1": "amazonaws.com", "mx-central-1": "amazonaws.com", "us-gov-west-1": "amazonaws.com",
            "cn-north-1": "amazonaws.com.cn", "cn-northwest-1": "amazonaws.com.cn", "eusc-de-east-1": "amazonaws.eu",
            "us-iso-east-1": "c2s.ic.gov", "us-isob-east-1": "sc2s.sgov.gov", "us-isof-south-1": "csp.hci.ic.gov",
            "eu-isoe-west-1": "cloud.adc-e.uk",
        ]
        for (region, suffix) in hosts {
            let aws = StubAWS(registration, device, .ok("{}"))
            let service = aws.service(region: region)
            _ = try await service.startLogin(startUrl: startUrl)
            _ = try await service.listAccounts(token: "t")
            XCTAssertEqual(aws.requests.map { URL(string: $0.url)?.host },
                           ["oidc.\(region).\(suffix)", "oidc.\(region).\(suffix)", "portal.sso.\(region).\(suffix)"])
        }
    }

    /// The region is part of the host that gets the token.
    func testAnythingButARegionIsRefusedBeforeSending() async throws {
        for region in ["", "evil.example/", "eu-north-1.evil.example", "x@evil.example#-a-1", "eu north 1"] {
            let aws = StubAWS(.ok("{}"))
            await assertThrows("Invalid AWS region") { try await aws.service(region: region).listAccounts(token: "t") }
            XCTAssertEqual(aws.requests.count, 0)
        }
    }

    func testErrorsNeverRepeatASecret() async throws {
        let portal = StubAWS(.portal("InvalidRequestException", status: 400, message: "bad token sso-token"))
        let oidc = StubAWS.Reply.http(400, headers: ["x-amzn-ErrorType": "InvalidRequestException"],
                                      body: #"{"error":"invalid_request","error_description":"bad client-secret device-code"}"#)
        let first = try unwrapped(await failure {
            try await portal.service().listAccounts(token: "sso-token")
        })
        let second = try unwrapped(await failure { try await StubAWS(oidc).service().pollForToken(login) })
        for error in [first, second] {
            for text in [error.localizedDescription, "\(error)", String(reflecting: error)] {
                for secret in ["sso-token", "client-secret", "device-code"] {
                    XCTAssertFalse(text.contains(secret), text)
                }
            }
            XCTAssertEqual(error.localizedDescription, "AWS answered with an error (InvalidRequestException).")
        }
    }

    func testNothingIsKeptOnDisk() {
        let configuration = URLSession.identityCenter.configuration
        XCTAssertNil(configuration.urlCache)
        XCTAssertNil(configuration.httpCookieStorage)
        XCTAssertEqual(configuration.timeoutIntervalForRequest, 60)
    }
}
