import AriaKit
import XCTest
@testable import AriaWatch

@MainActor
final class GlanceRefresherTests: XCTestCase {
    private var reloads = 0

    private func makeStore() -> GlanceStore {
        reloads = 0
        let defaults = UserDefaults(suiteName: "glance-tests-\(UUID().uuidString)")!
        return GlanceStore(defaults: defaults, reload: { [unowned self] in reloads += 1 })
    }

    private func message(_ id: String, read: Bool) -> PbxApiClient.VoicemailMessage {
        PbxApiClient.VoicemailMessage(
            id: id, boxId: "box", callerId: "200", durationSecs: 10, read: read,
            createdAt: Date(timeIntervalSince1970: 100), transcription: nil)
    }

    private func call(_ id: String, at: TimeInterval, missed: Bool) -> PbxApiClient.ServerCall {
        PbxApiClient.ServerCall(
            id: id, direction: "inbound", fromUri: "sip:200@pbx", toUri: "sip:101@pbx",
            fromNumber: "200", fromName: nil, toNumber: nil, toName: nil,
            disposition: missed ? "no_answer" : "answered", startedAt: Date(timeIntervalSince1970: at),
            answeredAt: nil, endedAt: nil, durationSecs: 5)
    }

    func testCombinesCounts() async {
        let store = makeStore()
        store.recentsSeenAt = Date(timeIntervalSince1970: 150)
        let pbx = FakeWatchPBX()
        pbx.voicemail = .success([message("a", read: false), message("b", read: false), message("c", read: true)])
        pbx.recents = .success([call("old", at: 100, missed: true), call("new", at: 200, missed: true),
                                call("ok", at: 300, missed: false)])
        let glance = await GlanceRefresher(pbx: pbx, store: store, ownExtension: "101").refresh()
        XCTAssertEqual(glance.unreadVoicemail, 2)
        XCTAssertEqual(glance.missedCalls, 1)
        XCTAssertNotNil(glance.updatedAt)
        XCTAssertEqual(store.load(), glance)
        XCTAssertEqual(reloads, 1)
    }

    func testFailedPartKeepsStoredValue() async {
        let store = makeStore()
        store.update { $0 = WatchGlance(unreadVoicemail: 5, missedCalls: 0, updatedAt: nil) }
        let pbx = FakeWatchPBX()
        pbx.voicemail = .failure(URLError(.notConnectedToInternet))
        pbx.recents = .success([call("new", at: 200, missed: true)])
        let glance = await GlanceRefresher(pbx: pbx, store: store, ownExtension: "101").refresh()
        XCTAssertEqual(glance.unreadVoicemail, 5)
        XCTAssertEqual(glance.missedCalls, 1)
    }

    func testFailedRecentsKeepsStoredMissed() async {
        let store = makeStore()
        store.update { $0 = WatchGlance(unreadVoicemail: 0, missedCalls: 4, updatedAt: nil) }
        let pbx = FakeWatchPBX()
        pbx.voicemail = .success([message("a", read: false)])
        pbx.recents = .failure(URLError(.timedOut))
        let glance = await GlanceRefresher(pbx: pbx, store: store, ownExtension: "101").refresh()
        XCTAssertEqual(glance.unreadVoicemail, 1)
        XCTAssertEqual(glance.missedCalls, 4)
    }

    func testNoVoicemailBoxIsZeroUnread() async {
        let store = makeStore()
        store.update { $0 = WatchGlance(unreadVoicemail: 3, missedCalls: 0, updatedAt: nil) }
        let pbx = FakeWatchPBX()
        pbx.voicemail = .success(nil)
        let glance = await GlanceRefresher(pbx: pbx, store: store, ownExtension: "101").refresh()
        XCTAssertEqual(glance.unreadVoicemail, 0)
    }

    func testUnchangedDoesNotReload() async {
        let store = makeStore()
        let pbx = FakeWatchPBX()
        pbx.voicemail = .success([message("a", read: false)])
        let refresher = GlanceRefresher(pbx: pbx, store: store, ownExtension: "101")
        _ = await refresher.refresh()
        XCTAssertEqual(reloads, 1)
        _ = await refresher.refresh()
        XCTAssertEqual(reloads, 1)
    }

    func testSignedOutClearsGlance() {
        let suite = "glance-wipe-\(UUID().uuidString)"
        let store = makeStore()
        let accounts = WatchAccountStore(defaults: UserDefaults(suiteName: suite)!, glance: store)
        store.update { $0 = WatchGlance(unreadVoicemail: 3, missedCalls: 2, updatedAt: Date()) }
        store.recentsSeenAt = Date()
        accounts.wipe()
        XCTAssertEqual(store.load(), .empty)
        XCTAssertNil(store.recentsSeenAt)
    }

    func testModelsWriteTheGlanceAfterARefresh() async {
        let store = makeStore()
        let pbx = FakeWatchPBX()
        pbx.voicemail = .success([message("a", read: false)])
        pbx.recents = .success([call("new", at: 200, missed: true)])
        let voicemail = VoicemailModel(pbx: pbx, glance: store)
        await voicemail.refresh()
        XCTAssertEqual(store.load().unreadVoicemail, 1)
        store.update { $0.missedCalls = 3 }
        let recents = RecentsModel(pbx: pbx, ownExtension: "101", seen: { store.recentsSeenAt = $0 }, glance: store)
        await recents.refresh()
        XCTAssertEqual(store.load().missedCalls, 0)
        XCTAssertEqual(store.recentsSeenAt, Date(timeIntervalSince1970: 200))
    }

    private func loadedVoicemail(_ store: GlanceStore, _ pbx: FakeWatchPBX) async -> VoicemailModel {
        pbx.voicemail = .success([message("a", read: false), message("b", read: false)])
        let model = VoicemailModel(pbx: pbx, glance: store, sessionEnded: {})
        await model.refresh()
        return model
    }

    func testOpeningAMessageLowersTheGlance() async {
        let store = makeStore()
        let pbx = FakeWatchPBX()
        let model = await loadedVoicemail(store, pbx)
        XCTAssertEqual(store.load().unreadVoicemail, 2)
        await model.open("a")
        XCTAssertEqual(store.load().unreadVoicemail, 1)
    }

    func testAFailedMarkReadRestoresTheGlance() async {
        let store = makeStore()
        let pbx = FakeWatchPBX()
        let model = await loadedVoicemail(store, pbx)
        pbx.markReadResult = .failure(URLError(.notConnectedToInternet))
        await model.open("a")
        XCTAssertEqual(store.load().unreadVoicemail, 2)
    }

    func testDeletingAnUnreadMessageLowersTheGlance() async {
        let store = makeStore()
        let pbx = FakeWatchPBX()
        let model = await loadedVoicemail(store, pbx)
        _ = await model.delete("b")
        XCTAssertEqual(store.load().unreadVoicemail, 1)
    }

    func testAFailedDeleteLeavesTheGlance() async {
        let store = makeStore()
        let pbx = FakeWatchPBX()
        let model = await loadedVoicemail(store, pbx)
        pbx.deleteResult = .failure(URLError(.timedOut))
        _ = await model.delete("b")
        XCTAssertEqual(store.load().unreadVoicemail, 2)
    }
}
