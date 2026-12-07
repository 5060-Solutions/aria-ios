import Foundation
import XCTest
@testable import AriaKit

final class UnregisterDeviceTests: XCTestCase {
    private var requests: [URLRequest] = []
    private var status = 204
    private var failure: Error?
    private var client: PbxApiClient!

    override func setUp() {
        super.setUp()
        requests = []
        status = 204
        failure = nil
        client = PbxApiClient(baseUrl: "https://pbx.example.com", transport: { [unowned self] request, _ in
            requests.append(request)
            if let failure { throw failure }
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                           headerFields: nil)!
            return (Data(), response)
        })
    }

    private func outcome() async throws -> UnregisterOutcome {
        try await client.unregisterDevice(jwt: "j", deviceId: "dev-w")
    }

    func testPostsTheDeviceId() async throws {
        _ = try await outcome()
        XCTAssertEqual(requests.last?.httpMethod, "POST")
        XCTAssertEqual(requests.last?.url?.path, "/api/v1/devices/unregister")
        let body = try XCTUnwrap(requests.last?.httpBody)
        let json = try JSONSerialization.jsonObject(with: body) as? [String: Any]
        XCTAssertEqual(json?["device_id"] as? String, "dev-w")
    }

    func testNoContentMeansRemoved() async throws {
        status = 204
        let result = try await outcome()
        XCTAssertEqual(result, .removed)
    }

    func testNotFoundMeansRemoved() async throws {
        status = 404
        let result = try await outcome()
        XCTAssertEqual(result, .removed)
    }

    func testBadGatewayMeansRetry() async throws {
        status = 502
        let result = try await outcome()
        XCTAssertEqual(result, .retry)
    }

    func testOtherServerErrorsMeanRetry() async throws {
        status = 500
        let result = try await outcome()
        XCTAssertEqual(result, .retry)
    }

    func testTransportErrorMeansRetry() async throws {
        failure = URLError(.notConnectedToInternet)
        let result = try await outcome()
        XCTAssertEqual(result, .retry)
    }

    func testUnprocessableMeansRejectedWithTheStatus() async throws {
        status = 422
        let result = try await outcome()
        XCTAssertEqual(result, .rejected(status: 422))
    }

    func testBadRequestIsRejectedToo() async throws {
        status = 400
        let result = try await outcome()
        XCTAssertEqual(result, .rejected(status: 400))
    }

    func testOtherClientErrorsAreRetried() async throws {
        status = 429
        let result = try await outcome()
        XCTAssertEqual(result, .retry)
    }

    /// A 401 is the session's to handle (a relogin), so it is thrown.
    func testUnauthorizedIsThrown() async {
        status = 401
        do {
            _ = try await outcome()
            XCTFail("expected a 401")
        } catch PbxApiClient.ApiError.httpError(let code, _) {
            XCTAssertEqual(code, 401)
        } catch {
            XCTFail("unexpected \(error)")
        }
    }
}
