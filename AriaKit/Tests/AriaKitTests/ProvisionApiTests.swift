import Foundation
import XCTest
@testable import AriaKit

/// `POST /api/v1/auth/provision`: the PBX names the SIP server for a tenant
/// domain, extension and SIP password.
final class ProvisionApiTests: XCTestCase {
    private var requests: [URLRequest] = []
    private var status = 200
    private var payload = "{}"
    private var client: PbxApiClient!

    override func setUp() {
        super.setUp()
        requests = []
        status = 200
        payload = "{}"
        client = PbxApiClient(baseUrl: "https://api.example.com/", transport: { [unowned self] request, _ in
            requests.append(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                           headerFields: nil)!
            return (Data(payload.utf8), response)
        })
    }

    private static let srvAnswer = """
    {"sip_server":"sip.ariaroute.com","sip_domain":"acme.ariaroute.com","sip_transport":"udp",
     "display_name":"Front Desk","username":"1001","stun_server":"203.0.113.5","stun_port":3478,
     "voicemail_enabled":true,"token":"jwt"}
    """

    func testItPostsTheDomainExtensionAndPasswordWithoutABearerToken() async throws {
        payload = Self.srvAnswer
        _ = try await client.provision(domain: "acme.ariaroute.com", username: "1001", password: "s3cret")

        let request = try XCTUnwrap(requests.last)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.absoluteString, "https://api.example.com/api/v1/auth/provision")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        let body = try XCTUnwrap(request.httpBody.flatMap {
            try JSONSerialization.jsonObject(with: $0) as? [String: String]
        })
        XCTAssertEqual(body, ["domain": "acme.ariaroute.com", "username": "1001", "password": "s3cret"])
    }

    func testAnSrvNameComesBackWithoutAPort() async throws {
        payload = Self.srvAnswer
        let answer = try await client.provision(domain: "acme.ariaroute.com", username: "1001", password: "pw")
        XCTAssertEqual(answer.sipServer, "sip.ariaroute.com")
        XCTAssertNil(answer.sipPort)
        XCTAssertEqual(answer.sipDomain, "acme.ariaroute.com")
        XCTAssertEqual(answer.sipTransport, "udp")
        XCTAssertEqual(answer.displayName, "Front Desk")
        XCTAssertEqual(answer.username, "1001")
    }

    func testAPlainHostComesBackWithItsPort() async throws {
        payload = """
        {"sip_server":"203.0.113.5","sip_port":5080,"sip_domain":"acme.example.com","sip_transport":"UDP",
         "display_name":"","username":"1001","stun_server":"203.0.113.5","stun_port":3478,
         "voicemail_enabled":false,"token":"jwt"}
        """
        let answer = try await client.provision(domain: "acme.example.com", username: "1001", password: "pw")
        XCTAssertEqual(answer.sipServer, "203.0.113.5")
        XCTAssertEqual(answer.sipPort, 5080)
        XCTAssertEqual(answer.sipTransport, "udp", "lowercased, as the device answer is")
    }

    func testAWrongPasswordIsAnHttpError() async {
        // The PBX answers a bare status, with no JSON body.
        status = 401
        payload = ""
        do {
            _ = try await client.provision(domain: "acme.ariaroute.com", username: "1001", password: "wrong")
            XCTFail("a 401 answered the provision call")
        } catch PbxApiClient.ApiError.httpError(let code, _) {
            XCTAssertEqual(code, 401)
        } catch {
            XCTFail("unexpected error \(error)")
        }
    }

    func testAnAnswerWithoutAServerIsADecodingError() async {
        payload = #"{"sip_domain":"acme.ariaroute.com"}"#
        do {
            _ = try await client.provision(domain: "acme.ariaroute.com", username: "1001", password: "pw")
            XCTFail("an answer without sip_server was accepted")
        } catch PbxApiClient.ApiError.decodingError {
        } catch {
            XCTFail("unexpected error \(error)")
        }

        payload = #"{"sip_server":"  "}"#
        do {
            _ = try await client.provision(domain: "acme.ariaroute.com", username: "1001", password: "pw")
            XCTFail("an empty sip_server was accepted")
        } catch PbxApiClient.ApiError.decodingError {
        } catch {
            XCTFail("unexpected error \(error)")
        }
    }
}
