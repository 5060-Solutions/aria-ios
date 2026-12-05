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

    // MARK: - Writes from an account that is gone

    /// Accounts over `glance`, holding generation 20.
    private func signedIn(_ glance: GlanceStore) -> WatchAccountStore {
        let accounts = WatchAccountStore(
            defaults: UserDefaults(suiteName: "glance-accounts-\(UUID().uuidString)")!, glance: glance)
        accounts.save(testPayload(generation: 20))
        accounts.heldGeneration = 20
        return accounts
    }

    func testAccountGlanceWritesForTheHeldAccount() async {
        let store = makeStore()
        let accounts = signedIn(store)
        defer { accounts.wipe() }
        let pbx = FakeWatchPBX()
        pbx.voicemail = .success([message("a", read: false)])
        let model = VoicemailModel(pbx: pbx, glance: AccountGlance(glance: store, account: accounts),
                                   sessionEnded: {})
        await model.refresh()
        XCTAssertEqual(store.load().unreadVoicemail, 1)
    }

    func testVoicemailAnswerAfterAWipeLeavesTheGlanceEmpty() async {
        let store = makeStore()
        let accounts = signedIn(store)
        let pbx = FakeWatchPBX()
        pbx.voicemail = .success([message("a", read: false)])
        pbx.onVoicemail = { accounts.wipe() }
        let model = VoicemailModel(pbx: pbx, glance: AccountGlance(glance: store, account: accounts),
                                   sessionEnded: {})
        await model.refresh()
        XCTAssertEqual(store.load(), .empty)
    }

    func testRecentsAnswerAfterAWipeLeavesTheGlanceEmpty() async {
        let store = makeStore()
        let accounts = signedIn(store)
        let pbx = FakeWatchPBX()
        pbx.recents = .success([call("new", at: 200, missed: true)])
        pbx.onRecents = { accounts.wipe() }
        let glance = AccountGlance(glance: store, account: accounts)
        let recents = RecentsModel(pbx: pbx, ownExtension: "101", seen: { glance.seen($0) }, glance: glance)
        await recents.refresh()
        XCTAssertEqual(store.load(), .empty)
        XCTAssertNil(store.recentsSeenAt)
    }

    func testBackgroundRefreshAfterAWipeLeavesTheGlanceEmpty() async {
        let store = makeStore()
        let accounts = signedIn(store)
        let pbx = FakeWatchPBX()
        pbx.voicemail = .success([message("a", read: false)])
        pbx.recents = .success([call("new", at: 200, missed: true)])
        pbx.onVoicemail = { accounts.wipe() }
        let glance = AccountGlance(glance: store, account: accounts)
        _ = await GlanceRefresher(pbx: pbx, store: store, ownExtension: "101",
                                  isCurrent: glance.isCurrent).refresh()
        XCTAssertEqual(store.load(), .empty)
    }

    /// A late answer for the previous account doesn't land on the next one.
    func testAnswerForAReplacedAccountIsDropped() async {
        let store = makeStore()
        let accounts = signedIn(store)
        defer { accounts.wipe() }
        let pbx = FakeWatchPBX()
        pbx.voicemail = .success([message("a", read: false)])
        pbx.onVoicemail = {
            accounts.wipe()
            accounts.save(testPayload(generation: 30, extensionNumber: "102"))
            accounts.heldGeneration = 30
        }
        let model = VoicemailModel(pbx: pbx, glance: AccountGlance(glance: store, account: accounts),
                                   sessionEnded: {})
        await model.refresh()
        XCTAssertEqual(store.load(), .empty)
    }

    /// SwiftUI's `.appRefresh(id)` handler only runs for a refresh whose
    /// userInfo is that id: a refresh scheduled with nil is dropped.
    func testScheduledRefreshCarriesTheTaskIdentifier() {
        var asked: [(date: Date, userInfo: (NSSecureCoding & NSObjectProtocol)?)] = []
        let before = Date()
        GlanceRefresher.scheduleNext { date, userInfo in asked.append((date, userInfo)) }
        XCTAssertEqual(asked.count, 1)
        XCTAssertEqual(asked.first?.userInfo as? String, GlanceRefresher.taskIdentifier)
        let delay = (asked.first?.date ?? before).timeIntervalSince(before)
        XCTAssertEqual(delay, GlanceRefresher.interval, accuracy: 5)
    }
}
