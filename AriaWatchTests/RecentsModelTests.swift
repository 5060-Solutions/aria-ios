import AriaKit
import XCTest
@testable import AriaWatch

@MainActor
final class RecentsModelTests: XCTestCase {
    private func call(_ id: String, at: TimeInterval) -> PbxApiClient.ServerCall {
        PbxApiClient.ServerCall(
            id: id, direction: "inbound", fromUri: "sip:200@pbx", toUri: "sip:101@pbx",
            fromNumber: "200", fromName: nil, toNumber: nil, toName: nil,
            disposition: "answered", startedAt: Date(timeIntervalSince1970: at),
            answeredAt: nil, endedAt: nil, durationSecs: 5)
    }

    func testLoadsAndMarksSeen() async {
        let pbx = FakeWatchPBX()
        pbx.recents = .success([call("a", at: 100), call("b", at: 300)])
        var seen: [Date] = []
        let model = RecentsModel(pbx: pbx, ownExtension: "101", seen: { seen.append($0) })
        XCTAssertEqual(model.state, .loading)
        await model.refresh()
        guard case .loaded(let calls) = model.state else { return XCTFail("not loaded: \(model.state)") }
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(seen, [Date(timeIntervalSince1970: 300)])
        XCTAssertEqual(pbx.recentLimits, [50])
    }

    func testFailureIsStated() async {
        let pbx = FakeWatchPBX()
        pbx.recents = .failure(URLError(.notConnectedToInternet))
        let model = RecentsModel(pbx: pbx, ownExtension: "101", seen: { _ in })
        await model.refresh()
        guard case .failed(let message) = model.state else { return XCTFail("not failed") }
        XCTAssertFalse(message.isEmpty)
    }

    func testNeedsPairingIsStated() async {
        let (store, _) = makeTestStore()
        let state = WatchState(store: store)
        let pbx = FakeWatchPBX()
        pbx.recents = .failure(PbxSessionError.notSignedIn)
        // The real session records the refusal before it throws.
        store.needsPairing = true
        let model = RecentsModel(pbx: pbx, ownExtension: "101", seen: { _ in },
                                 sessionEnded: { state.reload() })
        await model.refresh()
        XCTAssertEqual(state.status, .needsPairing)
        guard case .failed = model.state else { return XCTFail("not failed") }
    }

    /// VoiceOver hears each call's direction, never an empty label.
    func testRowsSpeakTheirDirection() {
        func recent(outbound: Bool, missed: Bool) -> RecentCall {
            RecentCall(id: "c", name: nil, number: "200", dialable: "200", outbound: outbound, missed: missed,
                       startedAt: Date(timeIntervalSince1970: 0))
        }
        XCTAssertEqual(recent(outbound: false, missed: false).directionLabel, "Incoming")
        XCTAssertEqual(recent(outbound: true, missed: false).directionLabel, "Outgoing")
        XCTAssertEqual(recent(outbound: false, missed: true).directionLabel, "Missed")
    }
}
