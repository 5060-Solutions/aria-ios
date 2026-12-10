import AriaKit
import XCTest
@testable import AriaSoftphone

/// Answers the first request with a 307 to `target` and records every
/// request that reaches it, so a test can see whether the redirect was
/// followed and what it carried.
final class RedirectingProtocol: URLProtocol {
    static var target = URL(string: "https://storage.example.net/blob")!
    static var seen: [URLRequest] = []

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RedirectingProtocol.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.seen.append(request)
        if request.url?.host == Self.target.host {
            let ok = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                     headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: ok, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(#"{"token":"t","extension_id":"e","tenant_id":"x"}"#.utf8))
        } else {
            let redirect = HTTPURLResponse(url: request.url!, statusCode: 307, httpVersion: nil,
                                           headerFields: ["Location": Self.target.absoluteString])!
            var next = URLRequest(url: Self.target)
            next.httpMethod = request.httpMethod
            next.httpBody = request.httpBody
            for (name, value) in request.allHTTPHeaderFields ?? [:] { next.setValue(value, forHTTPHeaderField: name) }
            client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: redirect)
            // If the redirect is not followed, the 3xx itself is the answer.
            client?.urlProtocol(self, didReceive: redirect, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class RedirectPolicyTests: XCTestCase {
    override func setUp() {
        super.setUp()
        RedirectingProtocol.seen = []
    }

    func testTheExtensionLoginNeverFollowsARedirect() async {
        let client = PbxApiClient(baseUrl: "https://api.example.com", session: RedirectingProtocol.session())
        do {
            _ = try await client.extensionLogin(extensionNumber: "1001", password: "hunter2", tenantDomain: "acme.example.com")
            XCTFail("a redirect answered the login")
        } catch {
            // The 307 itself is the answer.
        }
        XCTAssertEqual(RedirectingProtocol.seen.compactMap(\.url?.host), ["api.example.com"],
                       "the password was re-sent to the redirect target")
    }

    func testTheProvisionCallNeverFollowsARedirect() async {
        let client = PbxApiClient(baseUrl: "https://api.example.com", session: RedirectingProtocol.session())
        do {
            _ = try await client.provision(domain: "acme.example.com", username: "1001", password: "hunter2")
            XCTFail("a redirect answered the provision call")
        } catch {
            // The 307 itself is the answer.
        }
        XCTAssertEqual(RedirectingProtocol.seen.compactMap(\.url?.host), ["api.example.com"],
                       "the password was re-sent to the redirect target")
    }

    func testAJsonApiGetNeverFollowsARedirect() async {
        let client = PbxApiClient(baseUrl: "https://api.example.com", session: RedirectingProtocol.session())
        _ = try? await client.send("GET", path: "/api/v1/me", token: "jwt-secret")
        XCTAssertEqual(RedirectingProtocol.seen.compactMap(\.url?.host), ["api.example.com"],
                       "a JSON GET followed a redirect")
    }

    func testAnMmsDownloadMayFollowToSignedStorage() async throws {
        let client = PbxApiClient(baseUrl: "https://api.example.com", session: RedirectingProtocol.session())
        _ = try await client.messagingAttachmentData(jwt: "jwt-secret", tenantId: "t1", attachmentId: "a1")
        XCTAssertEqual(RedirectingProtocol.seen.compactMap(\.url?.host), ["api.example.com", "storage.example.net"])
        XCTAssertNil(RedirectingProtocol.seen.last?.value(forHTTPHeaderField: "Authorization"))
    }

    func testARequestWithABodyNeverFollowsARedirect() async {
        let client = PbxApiClient(baseUrl: "https://api.example.com", session: RedirectingProtocol.session())
        _ = try? await client.updatePushToken(jwt: "jwt-secret", deviceId: "d1", pushToken: "push")
        XCTAssertEqual(RedirectingProtocol.seen.compactMap(\.url?.host), ["api.example.com"])
    }

    func testAGetFollowsToSignedStorageWithoutTheBearerToken() {
        var original = URLRequest(url: URL(string: "https://api.example.com/v1/audio")!)
        original.setValue("Bearer secret", forHTTPHeaderField: "Authorization")
        var redirect = URLRequest(url: URL(string: "https://storage.example.net/blob?sig=1")!)
        redirect.setValue("Bearer secret", forHTTPHeaderField: "Authorization")

        let next = RedirectPolicy.decide(.signedGet, original: original, redirect: redirect)
        XCTAssertEqual(next?.url?.host, "storage.example.net")
        XCTAssertNil(next?.value(forHTTPHeaderField: "Authorization"))
    }

    func testASameOriginGetKeepsItsHeader() {
        var original = URLRequest(url: URL(string: "https://api.example.com/v1/a")!)
        original.setValue("Bearer secret", forHTTPHeaderField: "Authorization")
        var redirect = URLRequest(url: URL(string: "https://api.example.com/v1/b")!)
        redirect.setValue("Bearer secret", forHTTPHeaderField: "Authorization")
        XCTAssertEqual(RedirectPolicy.decide(.signedGet, original: original, redirect: redirect)?
            .value(forHTTPHeaderField: "Authorization"), "Bearer secret")
    }

    func testARedirectDowngradedToCleartextOrToAPostIsRefused() {
        let original = URLRequest(url: URL(string: "https://api.example.com/v1/a")!)
        XCTAssertNil(RedirectPolicy.decide(.signedGet, original: original,
                                           redirect: URLRequest(url: URL(string: "http://storage.example.net/b")!)))
        var post = URLRequest(url: URL(string: "https://storage.example.net/b")!)
        post.httpMethod = "POST"
        XCTAssertNil(RedirectPolicy.decide(.signedGet, original: original, redirect: post))
        XCTAssertNil(RedirectPolicy.decide(.never, original: original,
                                           redirect: URLRequest(url: URL(string: "https://api.example.com/b")!)))
    }
}
