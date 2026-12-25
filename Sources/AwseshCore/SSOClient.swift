import Foundation

/// The two IAM Identity Center APIs, as plain JSON over HTTPS. None of the
/// calls sesh-bar makes is signed: OIDC takes the client secret in the body,
/// the portal takes the SSO token in a header.
struct SSOClient: Sendable {
    enum Service: Sendable {
        case oidc
        case portal

        fileprivate var hostPrefix: String {
            switch self {
            case .oidc: return "oidc"
            case .portal: return "portal.sso"
            }
        }
    }

    /// How long to wait before the next attempt, given how many have failed.
    typealias Backoff = @Sendable (_ failures: Int) -> TimeInterval

    /// Up to 1 s, then up to 2 s, as in the AWS SDKs.
    static let jittered: Backoff = { .random(in: 0...1) * pow(2, Double($0 - 1)) }
    static let maxAttempts = 3

    let region: String
    var session: URLSession = .identityCenter
    var sleep: @Sendable (TimeInterval) async throws -> Void = {
        try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000))
    }

    func post(_ path: String, _ body: [String: String], backoff: Backoff = jittered) async throws -> JSONObject {
        var request = URLRequest(url: try url(.oidc, path))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        return try await send(request, to: .oidc, backoff: backoff,
                              secrets: [body["clientSecret"], body["deviceCode"]].compactMap { $0 })
    }

    func get(_ path: String, token: String, _ query: KeyValuePairs<String, String?> = [:]) async throws -> JSONObject {
        var request = URLRequest(url: try url(.portal, path, query))
        request.setValue(token, forHTTPHeaderField: "x-amz-sso_bearer_token")
        return try await send(request, to: .portal, backoff: Self.jittered, secrets: [token])
    }

    // MARK: - Addresses

    private func url(_ service: Service, _ path: String,
                     _ query: KeyValuePairs<String, String?> = [:]) throws -> URL {
        // The region comes from a file and ends up in the name of the host
        // that is sent the token, so nothing but a region may get through.
        try AwseshValidation.region(region)
        var url = URLComponents()
        url.scheme = "https"
        url.host = "\(service.hostPrefix).\(region).\(Self.dnsSuffix(region: region))"
        url.path = path
        let items = query.compactMap { name, value in value.map { "\(name)=\(Self.encoded($0))" } }
        if !items.isEmpty { url.percentEncodedQuery = items.joined(separator: "&") }
        guard let url = url.url else { throw AwseshValidation.Failure.region(region) }
        return url
    }

    /// From the AWS SDKs' `partitions.json`. GovCloud shares the commercial suffix.
    static func dnsSuffix(region: String) -> String {
        let suffixes = [
            "cn-": "amazonaws.com.cn",
            "eusc-": "amazonaws.eu",
            "us-iso-": "c2s.ic.gov",
            "us-isob-": "sc2s.sgov.gov",
            "us-isof-": "csp.hci.ic.gov",
            "eu-isoe-": "cloud.adc-e.uk",
        ]
        return suffixes.first { region.hasPrefix($0.key) }?.value ?? "amazonaws.com"
    }

    /// `URLQueryItem` leaves `+` alone, which AWS reads as a space. Role names
    /// may contain one, and page tokens are often base64.
    private static func encoded(_ value: String) -> String {
        let unreserved = CharacterSet(charactersIn:
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? ""
    }

    // MARK: - Sending

    /// Throttling, server errors and dropped connections get another try;
    /// everything else, such as a pending sign-in, is an answer.
    private func send(_ request: URLRequest, to service: Service, backoff: Backoff,
                      secrets: [String]) async throws -> JSONObject {
        var failures = 0
        while true {
            do {
                return try await attempt(request, to: service, secrets: secrets)
            } catch where Self.isTransient(error) && failures + 1 < Self.maxAttempts {
                failures += 1
                try await sleep(backoff(failures))
            }
        }
    }

    private func attempt(_ request: URLRequest, to service: Service, secrets: [String]) async throws -> JSONObject {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request, delegate: RedirectRefusal())
        } catch let error as URLError where error.code == .cancelled && Task.isCancelled {
            throw CancellationError()
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        // Read leniently, like the AWS SDKs: a field of the wrong type counts as missing.
        let body = try? JSONDecoder().decode(JSONObject.self, from: data)
        guard (200..<300).contains(status) else {
            throw SSORequestError(service: service, status: status,
                                  typeHeader: (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "x-amzn-ErrorType"),
                                  body: body ?? [:], secrets: secrets)
        }
        guard let body else { throw SSOServiceError.unreadableResponse }
        return body
    }

    private static func isTransient(_ error: Error) -> Bool {
        switch error {
        case let error as SSORequestError:
            return error.type == "TooManyRequestsException" || [408, 429, 500, 502, 503, 504].contains(error.status)
        case let error as URLError:
            return [.timedOut, .networkConnectionLost, .secureConnectionFailed].contains(error.code)
        default:
            return false
        }
    }
}

/// An error AWS answered with. Holds no part of the request.
struct SSORequestError: LocalizedError {
    let service: SSOClient.Service
    let status: Int
    /// The exception's name, such as `UnauthorizedException`.
    let type: String?
    /// The OAuth error code that OIDC adds, such as `authorization_pending`.
    let oauthCode: String?
    /// AWS's own explanation, unless it repeats a secret from the request.
    let message: String?

    init(service: SSOClient.Service, status: Int, typeHeader: String?, body: JSONObject, secrets: [String]) {
        self.service = service
        self.status = status
        type = (typeHeader ?? body["code"]?.string ?? body["__type"]?.string).map(Self.name)
        oauthCode = service == .oidc ? body["error"]?.string : nil
        let text = body["error_description"]?.string ?? body["message"]?.string ?? body["Message"]?.string
        message = text.flatMap { text in
            text.isEmpty || secrets.contains { !$0.isEmpty && text.contains($0) } ? nil : text
        }
    }

    /// `com.amazonaws.sso#Name:http://…` names the exception `Name`.
    private static func name(_ type: String) -> String {
        let name = type.split(separator: "#", maxSplits: 1).last ?? ""
        return (name.split(separator: ":", maxSplits: 1).first ?? "").trimmingCharacters(in: .whitespaces)
    }

    func isOIDC(_ type: String, _ oauthCode: String) -> Bool {
        service == .oidc && (self.type == type || self.oauthCode == oauthCode)
    }

    /// Only by name: a bare 401 may come from something between here and AWS.
    var isTokenRejection: Bool {
        (service == .portal && type == "UnauthorizedException") || isOIDC("AccessDeniedException", "access_denied")
    }

    var errorDescription: String? {
        message ?? "AWS answered with an error (\(type ?? "HTTP \(status)"))."
    }
}

/// URLSession would repeat the token header, or a POST's secrets, to wherever
/// a redirect points. AWS never redirects these calls, so take it as an error.
private final class RedirectRefusal: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

extension URLSession {
    static let identityCenter = URLSession(configuration: .identityCenter)
}

extension URLSessionConfiguration {
    /// The system's proxy settings, but nothing kept on disk: the shared
    /// session would cache role credentials there.
    static var identityCenter: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 60
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieStorage = nil
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        return configuration
    }
}
