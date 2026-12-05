import AriaKit
import XCTest
@testable import AriaSoftphone

/// Caller verification: the PBX's verdict on a carrier call's caller ID, read
/// from the push and the call records, shown only when the user opts in.
final class CallerVerificationTests: XCTestCase {
    private let gateway = "https://push.example.com"

    // MARK: Push

    func testAnApnsObjectIsRead() {
        let verification = CallerVerification.parse(
            ["callerVerification": ["result": "passed", "attest": "A"]])
        XCTAssertEqual(verification, CallerVerification(result: .passed, attest: .a))
    }

    func testFcmStringsAreRead() {
        let verification = CallerVerification.parse(["callerVerification": "passed", "callerAttest": "B"])
        XCTAssertEqual(verification, CallerVerification(result: .passed, attest: .b))
    }

    func testAbsentOrUnknownResultIsNothing() {
        XCTAssertNil(CallerVerification.parse([:]))
        XCTAssertNil(CallerVerification.parse(["callerVerification": ["result": "maybe"]]))
        XCTAssertNil(CallerVerification.parse(["callerVerification": 7]))
    }

    func testAttestationOnlyCountsWithPassed() {
        XCTAssertNil(CallerVerification(result: .failed, attest: .a).attest)
        XCTAssertNil(CallerVerification(result: .none, attest: .a).attest)
        XCTAssertNil(CallerVerification.parse(["callerVerification": ["result": "failed", "attest": "A"]])?.attest)
    }

    func testAnUnknownAttestationIsAbsent() {
        let verification = CallerVerification.parse(["callerVerification": ["result": "passed", "attest": "Z"]])
        XCTAssertEqual(verification, CallerVerification(result: .passed, attest: nil))
    }

    func testThePushCarriesTheVerification() throws {
        let payload: [AnyHashable: Any] = [
            "callToken": "t", "callerUri": "+15551234567",
            "callerVerification": ["result": "passed", "attest": "A"],
        ]
        let push = try IncomingPush.parse(payload, configuredGateway: gateway).get()
        XCTAssertEqual(push.callerVerification, CallerVerification(result: .passed, attest: .a))
        XCTAssertNil(try IncomingPush.parse(["callToken": "t"], configuredGateway: gateway).get().callerVerification)
    }

    // MARK: Mapping

    func testBadgeMapping() {
        XCTAssertEqual(CallerVerification(result: .passed, attest: .a).badge, .verified)
        XCTAssertEqual(CallerVerification(result: .passed, attest: .b).badge, .partial)
        XCTAssertEqual(CallerVerification(result: .passed, attest: .c).badge, .partial)
        XCTAssertEqual(CallerVerification(result: .passed).badge, .partial)
        XCTAssertEqual(CallerVerification(result: .failed).badge, .failed)
        XCTAssertNil(CallerVerification(result: .none).badge)
    }

    func testBadgeWords() {
        XCTAssertEqual(CallerVerification.Badge.verified.label, "Verified caller")
        XCTAssertEqual(CallerVerification.Badge.partial.label, "Partially verified")
        XCTAssertEqual(CallerVerification.Badge.failed.label, "Caller ID could not be verified")
    }

    // MARK: Setting

    func testTheSettingIsOffByDefault() {
        let defaults = UserDefaults(suiteName: "CallerVerificationTests.\(UUID())")!
        XCTAssertFalse(CallerVerificationSetting.isEnabled(defaults))
        defaults.set(true, forKey: CallerVerificationSetting.key)
        XCTAssertTrue(CallerVerificationSetting.isEnabled(defaults))
    }

    func testNothingIsShownWhileTheSettingIsOff() {
        let passed = CallerVerification(result: .passed, attest: .a)
        XCTAssertNil(CallerVerificationSetting.badge(for: passed, enabled: false))
        XCTAssertEqual(CallerVerificationSetting.badge(for: passed, enabled: true), .verified)
    }

    func testCallKitNameFollowsTheSetting() {
        let passed = CallerVerification(result: .passed, attest: .a)
        XCTAssertEqual(CallerVerificationSetting.callKitName("Ada", uri: "1", verification: passed, enabled: true),
                       "Ada · Verified caller")
        XCTAssertEqual(CallerVerificationSetting.callKitName(nil, uri: "+1555", verification: passed, enabled: true),
                       "+1555 · Verified caller")
        XCTAssertEqual(CallerVerificationSetting.callKitName("Ada", uri: "1", verification: passed, enabled: false), "Ada")
        XCTAssertNil(CallerVerificationSetting.callKitName(nil, uri: "1", verification: nil, enabled: true))
        XCTAssertEqual(CallerVerificationSetting.callKitName("Ada", uri: "1",
                                                             verification: CallerVerification(result: .none), enabled: true), "Ada")
    }

    // MARK: Call records

    private func serverCall(_ extra: String) throws -> PbxApiClient.ServerCall {
        let json = """
        {"id":"s1","direction":"inbound","from_uri":"sip:+15551234567@x","to_uri":"sip:1001@acme",
         "from_number":"+15551234567","from_name":null,"to_number":"1001","to_name":null,
         "disposition":"answered","started_at":"2026-12-01T10:00:00Z","answered_at":null,"ended_at":null,
         "duration_secs":42\(extra)}
        """
        return try PbxApiClient.jsonDecoder.decode(PbxApiClient.ServerCall.self, from: Data(json.utf8))
    }

    func testACdrDecodesTheVerification() throws {
        let call = try serverCall(#","caller_verification":{"result":"passed","attest":"A"}"#)
        XCTAssertEqual(call.callerVerification, CallerVerification(result: .passed, attest: .a))
    }

    func testACdrWithNullOrNoVerificationDecodes() throws {
        XCTAssertNil(try serverCall(#","caller_verification":null"#).callerVerification)
        XCTAssertNil(try serverCall("").callerVerification)
    }

    func testAnUnknownResultNeverFailsTheRecord() throws {
        let call = try serverCall(#","caller_verification":{"result":"future","attest":"A","extra":1}"#)
        XCTAssertEqual(call.callerVerification?.result, CallerVerification.Result.none)
        XCTAssertNil(call.callerVerification?.badge)
    }

    func testAServerRecordCarriesItIntoHistory() throws {
        let call = try serverCall(#","caller_verification":{"result":"failed"}"#)
        let record = CallRecord(server: call, ownExtension: "1001")
        XCTAssertEqual(record.callerVerification, CallerVerification(result: .failed))
    }

    func testMergingTagsThePhonesOwnRecord() throws {
        let call = try serverCall(#","caller_verification":{"result":"passed","attest":"C"}"#)
        let started = call.startedAt
        let local = CallRecord(direction: .inbound, remoteUri: "+15551234567", remoteName: nil,
                               startedAt: started, duration: 42, outcome: .answered)
        let merged = CallHistoryStore.merge(local: [local], server: [call], ownExtension: "1001")
        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged.first?.serverId, "s1")
        XCTAssertEqual(merged.first?.callerVerification, CallerVerification(result: .passed, attest: .c))
    }

    func testHistoryWrittenBeforeTheFieldStillLoads() throws {
        let old = """
        {"id":"\(UUID())","direction":"inbound","remoteUri":"1","startedAt":0,"duration":3,"outcome":"answered"}
        """
        let record = try JSONDecoder().decode(CallRecord.self, from: Data(old.utf8))
        XCTAssertNil(record.callerVerification)
    }

    func testARecordKeepsTheVerificationThroughTheStore() throws {
        var call = ActiveCall(uuid: UUID(), callToken: "t", remoteUri: "+1555", remoteName: nil,
                              direction: .inbound, state: .connected)
        call.callerVerification = CallerVerification(result: .passed, attest: .a)
        let record = CallRecord(call: call, outcome: .answered)
        let data = try JSONEncoder().encode(record)
        XCTAssertEqual(try JSONDecoder().decode(CallRecord.self, from: data).callerVerification,
                       CallerVerification(result: .passed, attest: .a))
    }
}
