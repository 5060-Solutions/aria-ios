import XCTest
import CallKit
@testable import AriaSoftphone

/// The PBX says why it canceled a ringing call (RFC 3326 `Reason`, passed on
/// by the gateway as `cancel_reason`): answered on another device or by
/// someone else is not a missed call, and a call coming back that rings in
/// 30 s rounds is filed missed once, not once per round.
final class AnsweredElsewhereTests: XCTestCase {
    private func ringing(_ token: String, uri: String = "+15550001111", returning: Bool = false) -> ActiveCall {
        var call = ActiveCall(uuid: UUID(), callToken: token, remoteUri: uri, remoteName: "Ann Lee",
                              direction: .inbound, state: .incoming)
        call.isReturning = returning
        return call
    }

    private func ended(_ call: ActiveCall, _ reason: EndReason, cancel: CancelReason?) -> CallInfo {
        CallInfo(callId: "incoming-\(call.callToken ?? "")", remoteUri: call.remoteUri, remoteName: call.remoteName,
                 state: .ended, direction: .inbound, muted: false, onHold: false, durationSecs: 0,
                 endReason: reason, cancelReason: cancel)
    }

    private func records(_ uri: String) -> [CallRecord] {
        CallHistoryStore.shared.records.filter { $0.remoteUri == uri }
    }

    func testACancelAnsweredElsewhereIsNotMissed() {
        let call = ringing("tok")
        let e = CallEnding.resolve(for: call, reason: .callerCancelled, cancelReason: .answeredElsewhere)
        XCTAssertEqual(e, CallEnding(callKitReason: .answeredElsewhere, outcome: .answeredElsewhere))
        XCTAssertFalse(CallRecord(call: call, outcome: e.outcome).isMissed)
    }

    func testARoundEndedOrNoReasonIsStillMissed() {
        let call = ringing("tok")
        XCTAssertEqual(CallEnding.resolve(for: call, reason: .callerCancelled, cancelReason: .roundEnded).outcome, .missed)
        XCTAssertEqual(CallEnding.resolve(for: call, reason: .callerCancelled, cancelReason: nil).outcome, .missed)
    }

    func testAnsweredElsewhereNeverChangesAConnectedCall() {
        var call = ringing("tok")
        call.connectedAt = Date()
        XCTAssertEqual(CallEnding.resolve(for: call, reason: .remoteHangup, cancelReason: .answeredElsewhere).outcome,
                       .answered)
    }

    func testOnlyAMissedRoundOfACallComingBackFolds() {
        XCTAssertTrue(CallManager.foldsIntoEarlierMiss(ringing("t", returning: true), outcome: .missed))
        XCTAssertFalse(CallManager.foldsIntoEarlierMiss(ringing("t"), outcome: .missed))
        XCTAssertFalse(CallManager.foldsIntoEarlierMiss(ringing("t", returning: true), outcome: .answeredElsewhere))
        var holdReturn = ringing("t", returning: true)
        holdReturn.holdReturnId = "hw-1"
        XCTAssertFalse(CallManager.foldsIntoEarlierMiss(holdReturn, outcome: .missed))
    }

    func testAnEndedRingAnsweredElsewhereIsFiledAnsweredElsewhere() {
        let manager = CallManager.shared
        let uri = "+1555\(UUID().uuidString)"
        let call = ringing("tok-ae-1", uri: uri)
        manager.loadFixture(calls: [call])
        defer { manager.loadFixture(calls: []) }
        // How a cause=200 CANCEL can arrive: the reason on its own.
        manager.updateCallState(info: ended(call, .callerCancelled, cancel: .answeredElsewhere))
        XCTAssertNil(manager.registry[call.uuid])
        XCTAssertEqual(records(uri).first?.outcome, .answeredElsewhere)
        XCTAssertEqual(records(uri).first?.isMissed, false)
    }

    func testRoundsOfACallComingBackAreFiledOnce() {
        let manager = CallManager.shared
        let uri = "+1555\(UUID().uuidString)"
        defer { manager.loadFixture(calls: []) }
        for round in 1...3 {
            let call = ringing("tok-rt-round-\(round)-\(uri)", uri: uri, returning: true)
            manager.loadFixture(calls: [call])
            manager.updateCallState(info: ended(call, .callerCancelled, cancel: .roundEnded))
            XCTAssertNil(manager.registry[call.uuid], "round \(round) ends")
        }
        XCTAssertEqual(records(uri).count, 1)
        XCTAssertEqual(records(uri).first?.outcome, .missed)
    }

    func testOrdinaryMissedCallsFromOneCallerAreEachFiled() {
        let manager = CallManager.shared
        let uri = "+1555\(UUID().uuidString)"
        defer { manager.loadFixture(calls: []) }
        for n in 1...2 {
            let call = ringing("tok-plain-\(n)-\(uri)", uri: uri)
            manager.loadFixture(calls: [call])
            manager.updateCallState(info: ended(call, .callerCancelled, cancel: nil))
        }
        XCTAssertEqual(records(uri).count, 2)
    }

    func testARoundAnsweredHereLetsTheNextMissBeFiled() {
        let manager = CallManager.shared
        let uri = "+1555\(UUID().uuidString)"
        defer { manager.loadFixture(calls: []) }
        let first = ringing("tok-rel-1-\(uri)", uri: uri, returning: true)
        manager.loadFixture(calls: [first])
        manager.updateCallState(info: ended(first, .callerCancelled, cancel: .roundEnded))
        let second = ringing("tok-rel-2-\(uri)", uri: uri, returning: true)
        manager.loadFixture(calls: [second])
        manager.updateCallState(info: ended(second, .callerCancelled, cancel: .answeredElsewhere))
        let third = ringing("tok-rel-3-\(uri)", uri: uri, returning: true)
        manager.loadFixture(calls: [third])
        manager.updateCallState(info: ended(third, .callerCancelled, cancel: .roundEnded))
        XCTAssertEqual(records(uri).map(\.outcome), [.missed, .answeredElsewhere, .missed])
    }
    func testARoundAnsweredHereThenMovedOnLetsTheNextMissBeFiled() {
        // Round one is missed and filed. Round two is answered here and later
        // moved on to another device (filed as moved on, not "answered").
        // When that move fails too, the call comes back again; its missed
        // round must be filed and notified, not folded into round one.
        let manager = CallManager.shared
        let uri = "+1555\(UUID().uuidString)"
        defer { manager.loadFixture(calls: []) }
        let first = ringing("tok-mv-1-\(uri)", uri: uri, returning: true)
        manager.loadFixture(calls: [first])
        manager.updateCallState(info: ended(first, .callerCancelled, cancel: .roundEnded))

        var second = ringing("tok-mv-2-\(uri)", uri: uri, returning: true)
        second.callId = "call-mv-2-\(uri)"
        second.connectedAt = Date()
        second.state = .connected
        manager.loadFixture(calls: [second])
        manager.updateCallState(info: CallInfo(
            callId: second.callId!, remoteUri: uri, remoteName: second.remoteName, state: .ended,
            direction: .inbound, muted: false, onHold: false, durationSecs: 60,
            endReason: .moved, cancelReason: nil))
        XCTAssertNil(manager.registry[second.uuid])

        let third = ringing("tok-mv-3-\(uri)", uri: uri, returning: true)
        manager.loadFixture(calls: [third])
        manager.updateCallState(info: ended(third, .callerCancelled, cancel: .roundEnded))
        XCTAssertEqual(records(uri).map(\.outcome), [.missed, .transferred, .missed])
    }
}
