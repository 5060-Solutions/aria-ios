import AriaKit
import XCTest
@testable import AriaWatch

/// The phone's own outcomes for the calls in Recents: kept for the held
/// account, laid over the PBX's records, and said in each row.
@MainActor
final class RecentOutcomesTests: XCTestCase {
    private var store: WatchAccountStore!

    override func setUp() {
        super.setUp()
        (store, _) = makeTestStore()
    }

    override func tearDown() {
        store.wipe()
        super.tearDown()
    }

    private func outcomes(extensionNumber: String = "101",
                          _ outcomes: [String: RecentOutcome]) -> WatchRecentOutcomes {
        WatchRecentOutcomes(tenantDomain: "acme.example.com", extensionNumber: extensionNumber, outcomes: outcomes)
    }

    private func call(_ id: String, at: TimeInterval = 100, disposition: String = "no_answer") -> PbxApiClient.ServerCall {
        PbxApiClient.ServerCall(
            id: id, direction: "inbound", fromUri: "sip:200@pbx", toUri: "sip:101@pbx",
            fromNumber: "200", fromName: nil, toNumber: nil, toName: nil,
            disposition: disposition, startedAt: Date(timeIntervalSince1970: at),
            answeredAt: nil, endedAt: nil, durationSecs: 0)
    }

    private func handler() -> WatchPairingHandler {
        WatchPairingHandler(store: store, signIn: { .network }, reply: { _ in })
    }

    // MARK: - Store

    func testOutcomesFromThePhoneAreKeptForTheHeldAccount() throws {
        store.save(testPayload())
        handler().handleRecentOutcomes(try outcomes(["cdr-1": .answeredElsewhere]).message())
        XCTAssertEqual(store.heldAccountOutcomes, ["cdr-1": .answeredElsewhere])
    }

    func testTheNewestOutcomesReplaceTheLast() throws {
        store.save(testPayload())
        handler().handleRecentOutcomes(try outcomes(["cdr-1": .answeredElsewhere]).message())
        handler().handleRecentOutcomes(try outcomes(["cdr-2": .declined]).message())
        XCTAssertEqual(store.heldAccountOutcomes, ["cdr-2": .declined])
    }

    func testAnotherAccountsOutcomesAreNotUsed() throws {
        store.save(testPayload(extensionNumber: "101"))
        handler().handleRecentOutcomes(try outcomes(extensionNumber: "102", ["cdr-1": .answeredElsewhere]).message())
        XCTAssertEqual(store.heldAccountOutcomes, [:])
    }

    func testAnotherMessageIsNotOutcomes() throws {
        store.save(testPayload())
        handler().handleRecentOutcomes(try WatchPairResult(generation: 1, deviceId: nil, error: nil).message())
        XCTAssertEqual(store.heldAccountOutcomes, [:])
    }

    func testWipeForgetsTheOutcomes() throws {
        store.save(testPayload())
        handler().handleRecentOutcomes(try outcomes(["cdr-1": .answeredElsewhere]).message())
        store.wipe()
        store.save(testPayload())
        XCTAssertEqual(store.heldAccountOutcomes, [:])
    }

    // MARK: - Recents and the glance

    func testRecentsShowThePhonesOutcome() async {
        let pbx = FakeWatchPBX()
        pbx.recents = .success([call("a", at: 200), call("b", at: 100)])
        let model = RecentsModel(pbx: pbx, ownExtension: "101", seen: { _ in },
                                 outcomes: { ["a": .answeredElsewhere] })
        await model.refresh()
        guard case .loaded(let calls) = model.state else { return XCTFail("not loaded: \(model.state)") }
        XCTAssertEqual(calls[0].outcome, .answeredElsewhere)
        XCTAssertFalse(calls[0].missed)
        XCTAssertNil(calls[1].outcome)
        XCTAssertTrue(calls[1].missed)
    }

    func testGlanceDoesNotCountCallsAnsweredElsewhere() async {
        let glance = GlanceStore(defaults: UserDefaults(suiteName: "outcome-glance-\(UUID().uuidString)")!, reload: {})
        let pbx = FakeWatchPBX()
        pbx.voicemail = .success([])
        pbx.recents = .success([call("a", at: 100), call("b", at: 200), call("c", at: 300)])
        let result = await GlanceRefresher(pbx: pbx, store: glance, ownExtension: "101",
                                           outcomes: { ["a": .answeredElsewhere, "b": .missedOnAnotherCall,
                                                        "c": .declined] }).refresh()
        XCTAssertEqual(result.missedCalls, 1)
    }

    // MARK: - Rows

    private func recent(_ outcome: RecentOutcome?, missed: Bool = false) -> RecentCall {
        RecentCall(id: "c", name: nil, number: "200", dialable: "200", outbound: false, missed: missed,
                   startedAt: Date(timeIntervalSince1970: 0), outcome: outcome)
    }

    /// The phone's History words, so both say the same thing.
    func testRowsSayThePhonesOutcome() {
        XCTAssertEqual(recent(.answeredElsewhere).outcomeLabel, "Answered elsewhere")
        XCTAssertEqual(recent(.missedOnAnotherCall, missed: true).outcomeLabel, "Missed while on another call")
        XCTAssertEqual(recent(.declined).outcomeLabel, "Declined")
        XCTAssertNil(recent(nil).outcomeLabel)
    }

    func testVoiceOverHearsThePhonesOutcome() {
        XCTAssertEqual(recent(.answeredElsewhere).directionLabel, "Answered elsewhere")
        XCTAssertEqual(recent(.missedOnAnotherCall, missed: true).directionLabel, "Missed while on another call")
        XCTAssertEqual(recent(nil, missed: true).directionLabel, "Missed")
    }
}
