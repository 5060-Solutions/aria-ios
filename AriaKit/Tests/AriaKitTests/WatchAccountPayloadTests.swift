import XCTest
@testable import AriaKit

final class WatchAccountPayloadTests: XCTestCase {
    private func body(_ message: [String: Any]) throws -> [String: Any] {
        let data = try XCTUnwrap(message["body"] as? Data)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func rebuilt(_ mutate: (inout [String: Any]) -> Void) throws -> [String: Any] {
        var json = try body(payload().message())
        mutate(&json)
        return ["kind": "pair", "body": try JSONSerialization.data(withJSONObject: json)]
    }

    func testRoundTrips() throws {
        let p = payload(sipRegistrar: "reg.example.com")
        XCTAssertEqual(WatchAccountPayload.from(message: try p.message()), p)
        XCTAssertEqual(try p.message()["kind"] as? String, "pair")
        XCTAssertNotNil(try body(p.message())["sip_password"])
    }

    func testDescriptionHidesPassword() {
        let p = payload()
        XCTAssertFalse(String(describing: p).contains(p.sipPassword))
        XCTAssertFalse("\(p)".contains(p.sipPassword))
        XCTAssertFalse(String(reflecting: p).contains(p.sipPassword))
        var dumped = ""
        dump(p, to: &dumped)
        XCTAssertFalse(dumped.contains(p.sipPassword))
        XCTAssertTrue(dumped.contains("101"))
    }

    func testMissingPasswordIsNil() throws {
        XCTAssertNil(WatchAccountPayload.from(message: try rebuilt { $0.removeValue(forKey: "sip_password") }))
        XCTAssertNil(WatchAccountPayload.from(message: try rebuilt { $0["sip_password"] = " " }))
        XCTAssertNil(WatchAccountPayload.from(message: try rebuilt { $0["extension_number"] = "" }))
        XCTAssertNil(WatchAccountPayload.from(message: try rebuilt { $0["tenant_domain"] = "  " }))
        XCTAssertNil(WatchAccountPayload.from(message: try rebuilt { $0["sip_domain"] = "" }))
    }

    func testCleartextApiIsNil() throws {
        XCTAssertNil(WatchAccountPayload.from(message: try payload(apiUrl: "http://pbx.example").message()))
        XCTAssertNil(WatchAccountPayload.from(message: try payload(apiUrl: " ").message()))
    }

    func testBadRegistrarOrTransportIsNil() throws {
        XCTAssertNil(WatchAccountPayload.from(message: try payload(sipRegistrar: "bad host/x").message()))
        XCTAssertNil(WatchAccountPayload.from(message: try payload(transport: "ws").message()))
        XCTAssertNotNil(WatchAccountPayload.from(message: try payload(transport: "TCP").message()))
    }

    func testSameAccount() {
        XCTAssertTrue(payload(generation: 1).sameAccount(as: payload(generation: 2, password: "other")))
        XCTAssertFalse(payload().sameAccount(as: payload(apiUrl: "https://other.example.com")))
        XCTAssertFalse(payload().sameAccount(as: payload(tenant: "x.example.com")))
    }

    func testOtherKindIsNil() throws {
        var m = try payload().message()
        m["kind"] = "pair-result"
        XCTAssertNil(WatchAccountPayload.from(message: m))
    }

    func testGarbageIsNil() {
        XCTAssertNil(WatchAccountPayload.from(message: ["kind": "pair", "body": Data("x".utf8)]))
        XCTAssertNil(WatchAccountPayload.from(message: ["kind": "pair"]))
    }

    func testPairResultRoundTripsWithError() throws {
        let r = WatchPairResult(generation: 7, deviceId: nil, error: .platformUnsupported)
        let m = try r.message()
        XCTAssertEqual(m["kind"] as? String, "pair-result")
        XCTAssertEqual(WatchPairResult.from(message: m), r)
        let ok = WatchPairResult(generation: 8, deviceId: "dev-1", error: nil)
        XCTAssertEqual(WatchPairResult.from(message: try ok.message()), ok)
        XCTAssertNil(WatchPairResult.from(message: try payload().message()))
    }

    func testStateRoundTrips() throws {
        let s = WatchPairingState(generation: 5, paired: false)
        XCTAssertEqual(WatchPairingState.from(context: try s.context()), s)
        XCTAssertEqual(WatchPairingState.fromSignedOut(message: try s.signedOutMessage()), s)
        XCTAssertEqual(try s.signedOutMessage()["kind"] as? String, "signed-out")
        XCTAssertNil(WatchPairingState.fromSignedOut(message: try s.context()))
        XCTAssertNil(WatchPairingState.from(context: [:]))
    }
}
