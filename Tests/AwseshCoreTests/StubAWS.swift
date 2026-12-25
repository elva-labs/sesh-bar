import Foundation
import XCTest
@testable import AwseshCore

/// Answers `SSOService`'s requests in order, without a network, and records
/// them along with the waits between attempts.
final class StubAWS: @unchecked Sendable {
    enum Reply {
        case http(Int, headers: [String: String], body: String)
        case failure(URLError.Code)
        case redirect(to: String)
        /// Never answers.
        case silence

        static func ok(_ body: String) -> Reply { .http(200, headers: [:], body: body) }

        /// An OIDC error the way AWS sends it.
        static func oidc(_ type: String, _ code: String, status: Int = 400) -> Reply {
            .http(status, headers: ["x-amzn-ErrorType": type],
                  body: #"{"error":"\#(code)","error_description":"About \#(code)"}"#)
        }

        /// A portal error the way AWS sends it.
        static func portal(_ type: String, status: Int, message: String = "From the portal") -> Reply {
            .http(status, headers: ["x-amzn-ErrorType": type],
                  body: #"{"message":"\#(message)","__type":"com.amazonaws.switchboard.portal#\#(type)"}"#)
        }
    }

    struct Request {
        let method: String
        let url: String
        let headers: [String: String]
        let body: String

        /// Header names aren't case-sensitive.
        func header(_ name: String) -> String? {
            headers.first { $0.key.lowercased() == name.lowercased() }?.value
        }

        func json() throws -> JSONObject {
            try JSONDecoder().decode(JSONObject.self, from: Data(body.utf8))
        }
    }

    private let lock = NSLock()
    private var replies: [Reply]
    private var recorded: [Request] = []
    private var slept: [TimeInterval] = []

    var requests: [Request] { lock.withLock { recorded } }
    var waits: [TimeInterval] { lock.withLock { slept } }
    var unused: Int { lock.withLock { replies.count } }

    init(_ replies: Reply...) {
        self.replies = replies
        StubProtocol.stub = self
    }

    func service(region: String = "eu-north-1") -> SSOService {
        let configuration = URLSessionConfiguration.identityCenter
        configuration.protocolClasses = [StubProtocol.self]
        return SSOService(client: SSOClient(region: region, session: URLSession(configuration: configuration),
                                            sleep: { wait in self.lock.withLock { self.slept.append(wait) } }))
    }

    fileprivate func answer(_ request: URLRequest) -> Reply? {
        let recording = Request(method: request.httpMethod ?? "", url: request.url?.absoluteString ?? "",
                                headers: request.allHTTPHeaderFields ?? [:], body: Self.body(of: request))
        return lock.withLock {
            recorded.append(recording)
            return replies.isEmpty ? nil : replies.removeFirst()
        }
    }

    /// URLSession hands a protocol the body as a stream.
    private static func body(of request: URLRequest) -> String {
        guard let stream = request.httpBodyStream else {
            return String(decoding: request.httpBody ?? Data(), as: UTF8.self)
        }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 {
            data.append(contentsOf: buffer[..<count])
        }
        return String(decoding: data, as: UTF8.self)
    }
}

private final class StubProtocol: URLProtocol {
    /// Tests in a process run one at a time.
    nonisolated(unsafe) static var stub: StubAWS?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let reply = Self.stub?.answer(request) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        switch reply {
        case .http(let status, let headers, let body):
            finish(HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!, body)
        case .failure(let code):
            client?.urlProtocol(self, didFailWithError: URLError(code))
        case .redirect(let target):
            let response = HTTPURLResponse(url: url, statusCode: 307, httpVersion: "HTTP/1.1",
                                           headerFields: ["Location": target])!
            var next = request
            next.url = URL(string: target)
            client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: response)
            finish(response, "")
        case .silence:
            break
        }
    }

    private func finish(_ response: HTTPURLResponse, _ body: String) {
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .allowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
