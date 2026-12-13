import XCTest
@testable import AriaSoftphone

/// A pushed call that ended before its offer was fetched (answered on another
/// device, or the caller gave up, while a cold launch was still registering).
/// The core reports the end with its reason as an `Ended` event and then
/// fails the fetch with `ENDED_BEFORE_OFFER`: the ring is left to that event,
/// so a call answered elsewhere is never filed missed.
final class EndedBeforeOfferTests: XCTestCase {
    private let manager = CallManager.shared
    private var savedBackstop: TimeInterval = 0

    override func setUp() {
        super.setUp()
        savedBackstop = manager.endedBeforeOfferBackstop
        manager.endedBeforeOfferBackstop = 0.2
    }

    override func tearDown() {
        manager.endedBeforeOfferBackstop = savedBackstop
        manager.loadFixture(calls: [])
        super.tearDown()
    }

    private static let endedBeforeOffer = MobileError.CallFailed(
        message: "Call failed: the call ended before its offer was fetched")

    private func ringing(_ uri: String) -> ActiveCall {
        ActiveCall(uuid: UUID(), callToken: "tok-ebo-\(UUID().uuidString)", remoteUri: uri, remoteName: "Ann Lee",
                   direction: .inbound, state: .incoming)
    }

    private func records(_ uri: String) -> [CallRecord] {
        CallHistoryStore.shared.records.filter { $0.remoteUri == uri }
    }

    /// Lets main-queue work due within `seconds` run.
    private func pass(_ seconds: TimeInterval) {
        let done = expectation(description: "time passes")
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { done.fulfill() }
        wait(for: [done], timeout: seconds + 5)
    }

    func testTheEventNamesTheRingTheCoreEnds() {
        let call = ringing("+15550002222")
        XCTAssertEqual(call.engineCallId, "incoming-\(call.callToken!)")
    }

    func testOnlyTheEndedBeforeOfferErrorWaitsForTheEvent() {
        XCTAssertEqual(CallManager.offerFailure(for: Self.endedBeforeOffer), .awaitEnded)
        XCTAssertEqual(CallManager.offerFailure(for: MobileError.CallFailed(message: "no call offer (HTTP 404)")), .fail)
        XCTAssertEqual(CallManager.offerFailure(for: MobileError.NetworkError(message: "offline")), .fail)
        XCTAssertEqual(CallManager.offerFailure(for: SipError.notConfigured), .fail)
    }

    func testAnsweredElsewhereBeforeTheOfferIsFiledAnsweredElsewhere() {
        let uri = "+1555\(UUID().uuidString)"
        let call = ringing(uri)
        manager.loadFixture(calls: [call])
        manager.offerFetchFailed(uuid: call.uuid, error: Self.endedBeforeOffer)
        XCTAssertNotNil(manager.registry[call.uuid], "left ringing for the core's Ended")
        manager.updateCallState(info: CallInfo(
            callId: "incoming-\(call.callToken!)", remoteUri: uri, remoteName: "Ann Lee", state: .ended,
            direction: .inbound, muted: false, onHold: false, durationSecs: 0,
            endReason: .answeredElsewhere, cancelReason: .answeredElsewhere))
        XCTAssertNil(manager.registry[call.uuid])
        pass(0.5)
        XCTAssertEqual(records(uri).map(\.outcome), [.answeredElsewhere], "no missed row, then or after the backstop")
    }

    func testTheBackstopEndsARingNoEventEnded() {
        let uri = "+1555\(UUID().uuidString)"
        let call = ringing(uri)
        manager.loadFixture(calls: [call])
        manager.offerFetchFailed(uuid: call.uuid, error: Self.endedBeforeOffer)
        XCTAssertNotNil(manager.registry[call.uuid])
        XCTAssertTrue(records(uri).isEmpty)
        pass(0.5)
        XCTAssertNil(manager.registry[call.uuid], "ended by the backstop")
        XCTAssertEqual(records(uri).map(\.outcome), [.missed])
    }

    func testAnyOtherFailureEndsTheRingAtOnce() {
        let uri = "+1555\(UUID().uuidString)"
        let call = ringing(uri)
        manager.loadFixture(calls: [call])
        manager.offerFetchFailed(uuid: call.uuid, error: MobileError.CallFailed(message: "no call offer (HTTP 404)"))
        XCTAssertNil(manager.registry[call.uuid])
        XCTAssertEqual(records(uri).map(\.outcome), [.missed])
    }
}
