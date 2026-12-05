import Foundation
import XCTest
@testable import AriaKit

final class WatchConnectedTests: XCTestCase {
    private var requests: [URLRequest] = []
    private var status = 200
    private var responseBody = #"{"nearby":[]}"#

    private func makeClient() -> PbxApiClient {
        PbxApiClient(baseUrl: "https://pbx.example.com") { [self] request, _ in
            requests.append(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Type": "application/json"])!
            return (Data(responseBody.utf8), response)
        }
    }

    private func bodyObject(_ request: URLRequest) throws -> [String: Any] {
        let data = try XCTUnwrap(request.httpBody)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testRequestShape() async throws {
        let report = WatchConnectedReport(deviceId: "w-1", connected: true, ageSecs: 3)
        _ = try await makeClient().reportWatchConnected(
            jwt: "tok", sipInstance: "urn:uuid:abc", report: report)
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.path, "/api/v1/me/devices/current/proximity")
        let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)
        XCTAssertEqual(components?.queryItems, [URLQueryItem(name: "sip_instance", value: "urn:uuid:abc")])
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer tok")
        let body = try bodyObject(request)
        XCTAssertEqual(Set(body.keys), ["watch_connected"])
        let inner = try XCTUnwrap(body["watch_connected"] as? [String: Any])
        XCTAssertEqual(inner["device_id"] as? String, "w-1")
        XCTAssertEqual(inner["connected"] as? Bool, true)
        XCTAssertEqual(inner["age_secs"] as? Int, 3)
    }

    func testAgeIsOmittedWhenNilAndClamped() async throws {
        _ = try await makeClient().reportWatchConnected(
            jwt: "t", sipInstance: "i", report: WatchConnectedReport(deviceId: "w", connected: false))
        let first = try XCTUnwrap(try bodyObject(requests[0])["watch_connected"] as? [String: Any])
        XCTAssertNil(first["age_secs"])
        XCTAssertEqual(first["connected"] as? Bool, false)
        XCTAssertEqual(WatchConnectedReport(deviceId: "w", connected: true, ageSecs: 500).ageSecs, 120)
        XCTAssertEqual(WatchConnectedReport(deviceId: "w", connected: true, ageSecs: -4).ageSecs, 0)
    }

    func testDecodesAcknowledgement() async throws {
        responseBody = #"{"nearby":[],"watch_connected":{"device_id":"w-1","connected":true,"reported_at":"2026-12-05T10:00:00Z"}}"#
        let ack = try await makeClient().reportWatchConnected(
            jwt: "t", sipInstance: "i", report: WatchConnectedReport(deviceId: "w-1", connected: true))
        XCTAssertEqual(ack?.deviceId, "w-1")
        XCTAssertEqual(ack?.connected, true)
        XCTAssertEqual(ack?.reportedAt, "2026-12-05T10:00:00Z")
    }

    func testMissingOrOddAcknowledgementIsLenient() async throws {
        let client = makeClient()
        let report = WatchConnectedReport(deviceId: "w", connected: true)
        responseBody = #"{"nearby":[]}"#
        let none = try await client.reportWatchConnected(jwt: "t", sipInstance: "i", report: report)
        XCTAssertNil(none)
        responseBody = ""
        let empty = try await client.reportWatchConnected(jwt: "t", sipInstance: "i", report: report)
        XCTAssertNil(empty)
        responseBody = #"{"watch_connected":{"connected":"yes","extra":1}}"#
        let odd = try await client.reportWatchConnected(jwt: "t", sipInstance: "i", report: report)
        XCTAssertNil(odd?.connected)
        XCTAssertNil(odd?.deviceId)
    }

    func testNotFoundAndUnprocessableAreRejected() async throws {
        for code in [404, 422] {
            status = code
            responseBody = #"{"error":"nope"}"#
            do {
                _ = try await makeClient().reportWatchConnected(
                    jwt: "t", sipInstance: "i", report: WatchConnectedReport(deviceId: "w", connected: true))
                XCTFail("expected a rejection for \(code)")
            } catch let error as WatchConnectedError {
                XCTAssertEqual(error, .rejected(code))
            }
        }
    }

    func testOtherFailuresStayHttpErrors() async throws {
        status = 500
        do {
            _ = try await makeClient().reportWatchConnected(
                jwt: "t", sipInstance: "i", report: WatchConnectedReport(deviceId: "w", connected: true))
            XCTFail("expected an error")
        } catch PbxApiClient.ApiError.httpError(let code, _) {
            XCTAssertEqual(code, 500)
        }
    }

    func testUserDeviceWithAndWithoutNewFields() throws {
        let old = Data(#"{"registration_id":"r1","online":true}"#.utf8)
        let a = try JSONDecoder().decode(UserDevice.self, from: old)
        XCTAssertNil(a.kind)
        XCTAssertNil(a.watchConnected)
        let new = Data(#"{"registration_id":"r2","online":true,"kind":"watch","watch_connected":true}"#.utf8)
        let b = try JSONDecoder().decode(UserDevice.self, from: new)
        XCTAssertEqual(b.kind, "watch")
        XCTAssertEqual(b.watchConnected, true)
        let odd = Data(#"{"registration_id":"r3","online":true,"kind":7,"watch_connected":null}"#.utf8)
        let c = try JSONDecoder().decode(UserDevice.self, from: odd)
        XCTAssertNil(c.kind)
        XCTAssertNil(c.watchConnected)
    }
}
