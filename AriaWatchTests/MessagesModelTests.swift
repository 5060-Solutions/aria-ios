import AriaKit
import XCTest
@testable import AriaWatch

@MainActor
final class MessagesModelTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func inbox(_ id: String) -> PbxApiClient.MessagingInbox {
        PbxApiClient.MessagingInbox(didId: id, number: "+1303555\(id)", lastInboundAt: nil, enabled: true)
    }

    private func conversation(_ number: String, minutesAgo: Double, optedOut: Bool = false)
        -> PbxApiClient.MessagingConversation {
        PbxApiClient.MessagingConversation(
            remoteNumber: number, messageCount: 1, lastBody: "Hello", lastDirection: "inbound",
            lastStatus: "received", lastAt: now.addingTimeInterval(-minutesAgo * 60), lastHasMedia: false,
            optedOut: optedOut)
    }

    private func model(_ pbx: FakeWatchPBX, keys: [String] = ["k1", "k2", "k3"]) -> MessagesModel {
        var remaining = keys
        return MessagesModel(pbx: pbx, makeKey: { remaining.isEmpty ? "extra" : remaining.removeFirst() },
                             sessionEnded: {})
    }

    func testMergesInboxesNewestFirst() async {
        let pbx = FakeWatchPBX()
        pbx.inboxList = .success([inbox("0100"), inbox("0200")])
        pbx.conversationLists = [
            "0100": [conversation("+13035550001", minutesAgo: 30), conversation("+13035550002", minutesAgo: 300)],
            "0200": [conversation("+13035550003", minutesAgo: 5)],
        ]
        let model = model(pbx)
        await model.refresh()
        XCTAssertEqual(model.rows.map(\.conversation.remoteNumber),
                       ["+13035550003", "+13035550001", "+13035550002"])
        XCTAssertEqual(model.rows.map(\.didId), ["0200", "0100", "0100"])
        XCTAssertEqual(Set(model.rows.map(\.id)).count, 3)
    }

    func testNoInboxHidesMessages() async {
        let pbx = FakeWatchPBX()
        pbx.inboxList = .success([])
        let model = model(pbx)
        await model.refresh()
        XCTAssertTrue(model.inboxes.isEmpty)
        XCTAssertTrue(model.rows.isEmpty)
    }

    func testOpenLoadsTheLastTwentyMessages() async {
        let pbx = FakeWatchPBX()
        pbx.threadResult = .success(PbxApiClient.MessagingThread(remoteNumber: "+13035550001", optedOut: false,
                                                                 messages: []))
        let model = model(pbx)
        await model.open(didId: "0100", number: "+13035550001")
        XCTAssertEqual(model.thread?.remoteNumber, "+13035550001")
        XCTAssertEqual(pbx.threadAsks.map(\.number), ["+13035550001"])
    }

    func testRetryReusesIdempotencyKey() async {
        let pbx = FakeWatchPBX()
        pbx.sendResults = [.failure(URLError(.timedOut)), .success(())]
        let model = model(pbx)
        let first = await model.reply(didId: "0100", to: "+13035550001", body: "On my way")
        XCTAssertFalse(first)
        let second = await model.reply(didId: "0100", to: "+13035550001", body: "On my way")
        XCTAssertTrue(second)
        XCTAssertEqual(pbx.sent.map(\.key), ["k1", "k1"])
        XCTAssertNil(model.error)
        XCTAssertFalse(model.sending)
    }

    func testNewBodyGetsNewKey() async {
        let pbx = FakeWatchPBX()
        pbx.sendResults = [.failure(URLError(.timedOut)), .success(())]
        let model = model(pbx)
        _ = await model.reply(didId: "0100", to: "+13035550001", body: "Yes")
        _ = await model.reply(didId: "0100", to: "+13035550001", body: "No")
        XCTAssertEqual(pbx.sent.map(\.key), ["k1", "k2"])
    }

    func testSuccessEndsTheAttempt() async {
        let pbx = FakeWatchPBX()
        let model = model(pbx)
        _ = await model.reply(didId: "0100", to: "+13035550001", body: "Yes")
        _ = await model.reply(didId: "0100", to: "+13035550001", body: "Yes")
        XCTAssertEqual(pbx.sent.map(\.key), ["k1", "k2"])
    }

    func testCarrierRefusalIsShown() async {
        let pbx = FakeWatchPBX()
        pbx.sendResults = [.failure(PbxApiClient.ApiError.httpError(statusCode: 502, message: "Carrier refused"))]
        let model = model(pbx)
        let ok = await model.reply(didId: "0100", to: "+13035550001", body: "Hi")
        XCTAssertFalse(ok)
        XCTAssertEqual(model.error, "Carrier refused")
    }

    func testAnswerFromThePBXEndsTheAttempt() async {
        let pbx = FakeWatchPBX()
        pbx.sendResults = [.failure(PbxApiClient.ApiError.httpError(statusCode: 502, message: "Carrier refused")),
                           .success(())]
        let model = model(pbx)
        _ = await model.reply(didId: "0100", to: "+13035550001", body: "Hi")
        _ = await model.reply(didId: "0100", to: "+13035550001", body: "Hi")
        XCTAssertEqual(pbx.sent.map(\.key), ["k1", "k2"])
    }

    func testEmptyAndTooLongAreNotSent() async {
        let pbx = FakeWatchPBX()
        let model = model(pbx)
        let empty = await model.reply(didId: "0100", to: "+13035550001", body: "  ")
        let long = await model.reply(didId: "0100", to: "+13035550001", body: String(repeating: "a", count: 600))
        XCTAssertFalse(empty)
        XCTAssertFalse(long)
        XCTAssertTrue(pbx.sent.isEmpty)
        XCTAssertNotNil(model.error)
    }

    func testOptedOutThreadIsNotSent() async {
        let pbx = FakeWatchPBX()
        pbx.threadResult = .success(PbxApiClient.MessagingThread(remoteNumber: "+13035550001", optedOut: true,
                                                                 messages: []))
        let model = model(pbx)
        await model.open(didId: "0100", number: "+13035550001")
        let ok = await model.reply(didId: "0100", to: "+13035550001", body: "Hi")
        XCTAssertFalse(ok)
        XCTAssertTrue(pbx.sent.isEmpty)
    }

    func testSuccessReloadsTheThread() async {
        let pbx = FakeWatchPBX()
        pbx.threadResult = .success(PbxApiClient.MessagingThread(remoteNumber: "+13035550001", optedOut: false,
                                                                 messages: []))
        let model = model(pbx)
        await model.open(didId: "0100", number: "+13035550001")
        _ = await model.reply(didId: "0100", to: "+13035550001", body: "Yes")
        XCTAssertEqual(pbx.threadAsks.count, 2)
    }

    private func model(_ pbx: FakeWatchPBX, ended: @escaping @MainActor () -> Void) -> MessagesModel {
        MessagesModel(pbx: pbx, makeKey: { "k" }, sessionEnded: ended)
    }

    func testOneFailingInboxKeepsTheOthers() async {
        let pbx = FakeWatchPBX()
        pbx.inboxList = .success([inbox("0100"), inbox("0200")])
        pbx.conversationLists = ["0100": [conversation("+13035550001", minutesAgo: 30)]]
        pbx.conversationFailures = ["0200": URLError(.badServerResponse)]
        let model = model(pbx)
        await model.refresh()
        XCTAssertEqual(model.inboxes.map(\.didId), ["0100", "0200"])
        XCTAssertEqual(model.rows.map(\.conversation.remoteNumber), ["+13035550001"])
        XCTAssertNil(model.error)
        XCTAssertTrue(model.loaded)
    }

    func testFailingInboxKeepsItsEarlierRows() async {
        let pbx = FakeWatchPBX()
        pbx.inboxList = .success([inbox("0100"), inbox("0200")])
        pbx.conversationLists = ["0100": [conversation("+13035550001", minutesAgo: 30)],
                                 "0200": [conversation("+13035550003", minutesAgo: 5)]]
        let model = model(pbx)
        await model.refresh()
        pbx.conversationFailures = ["0200": URLError(.timedOut)]
        await model.refresh()
        XCTAssertEqual(model.rows.map(\.conversation.remoteNumber), ["+13035550003", "+13035550001"])
        XCTAssertNil(model.error)
    }

    func testEveryInboxFailingShowsTheError() async {
        let pbx = FakeWatchPBX()
        pbx.inboxList = .success([inbox("0100"), inbox("0200")])
        pbx.conversationFailures = ["0100": URLError(.timedOut), "0200": URLError(.timedOut)]
        let model = model(pbx)
        await model.refresh()
        XCTAssertNotNil(model.error)
        XCTAssertFalse(model.loaded)
    }

    func testInboxListFailingShowsTheError() async {
        let pbx = FakeWatchPBX()
        pbx.inboxList = .failure(URLError(.notConnectedToInternet))
        let model = model(pbx)
        await model.refresh()
        XCTAssertNotNil(model.error)
        XCTAssertTrue(model.rows.isEmpty)
    }

    func testNotSignedInEndsTheSession() async {
        let pbx = FakeWatchPBX()
        pbx.inboxList = .failure(PbxSessionError.notSignedIn)
        var ended = 0
        let model = model(pbx, ended: { ended += 1 })
        await model.refresh()
        XCTAssertEqual(ended, 1)
        pbx.sendResults = [.failure(PbxSessionError.notSignedIn)]
        let ok = await model.reply(didId: "0100", to: "+13035550001", body: "Hi")
        XCTAssertFalse(ok)
        XCTAssertEqual(ended, 2)
    }

    func testNotSignedInOnOneInboxEndsTheSession() async {
        let pbx = FakeWatchPBX()
        pbx.inboxList = .success([inbox("0100"), inbox("0200")])
        pbx.conversationFailures = ["0200": PbxSessionError.notSignedIn]
        var ended = 0
        let model = model(pbx, ended: { ended += 1 })
        await model.refresh()
        XCTAssertEqual(ended, 1)
    }

    func testUnauthorizedAnswersAreMasked() async {
        for code in [401, 403] {
            let pbx = FakeWatchPBX()
            pbx.sendResults = [.failure(PbxApiClient.ApiError.httpError(statusCode: code, message: "token abc expired"))]
            let model = model(pbx)
            let ok = await model.reply(didId: "0100", to: "+13035550001", body: "Hi")
            XCTAssertFalse(ok)
            XCTAssertEqual(model.error, "Couldn't send. Try again.")
        }
    }

    func testReplyFromRecentsChecksOptOutBeforeSending() async {
        let pbx = FakeWatchPBX()
        pbx.threadResult = .success(PbxApiClient.MessagingThread(remoteNumber: "+13035550001", optedOut: true,
                                                                 messages: []))
        let model = model(pbx)
        // No thread opened: Reply came straight from a recent call.
        let ok = await model.reply(didId: "0100", to: "+13035550001", body: "Hi")
        XCTAssertFalse(ok)
        XCTAssertTrue(pbx.sent.isEmpty)
        XCTAssertEqual(pbx.threadAsks.map(\.number), ["+13035550001"])
        XCTAssertEqual(model.error, "This person opted out of texts")
    }

    func testPrepareReplyLoadsTheThreadAndClearsAStaleError() async {
        let pbx = FakeWatchPBX()
        pbx.inboxList = .failure(URLError(.timedOut))
        let model = model(pbx)
        await model.refresh()
        XCTAssertNotNil(model.error)
        pbx.threadResult = .success(PbxApiClient.MessagingThread(remoteNumber: "+13035550001", optedOut: true,
                                                                 messages: []))
        await model.prepareReply(didId: "0100", to: "+13035550001")
        XCTAssertNil(model.error)
        XCTAssertEqual(model.thread?.optedOut, true)
    }

    func testPrepareReplyReplacesAnotherNumbersThread() async {
        let pbx = FakeWatchPBX()
        pbx.threadResult = .success(PbxApiClient.MessagingThread(remoteNumber: "+13035550001", optedOut: false,
                                                                 messages: []))
        let model = model(pbx)
        await model.open(didId: "0100", number: "+13035550001")
        pbx.threadResult = .success(PbxApiClient.MessagingThread(remoteNumber: "+13035550002", optedOut: true,
                                                                 messages: []))
        await model.prepareReply(didId: "0100", to: "+13035550002")
        XCTAssertEqual(model.thread?.remoteNumber, "+13035550002")
        XCTAssertEqual(pbx.threadAsks.count, 2)
    }

    func testThreadMessagesAreSortedOldestFirstOnce() async {
        func message(_ id: String, minutesAgo: Double) -> PbxApiClient.MessagingMessage {
            PbxApiClient.MessagingMessage(id: id, direction: "inbound", body: id, status: "received",
                                          createdAt: now.addingTimeInterval(-minutesAgo * 60),
                                          remoteNumber: "+13035550001")
        }
        let pbx = FakeWatchPBX()
        pbx.threadResult = .success(PbxApiClient.MessagingThread(
            remoteNumber: "+13035550001", optedOut: false,
            messages: [message("new", minutesAgo: 1), message("old", minutesAgo: 90), message("mid", minutesAgo: 30)]))
        let model = model(pbx)
        await model.open(didId: "0100", number: "+13035550001")
        XCTAssertEqual(model.threadMessages.map(\.id), ["old", "mid", "new"])
    }

    /// Two inboxes texting the same number keep separate threads: the opt-out
    /// of one inbox's thread is checked, not the other's.
    func testThreadIsPerInboxAndNumber() async {
        let pbx = FakeWatchPBX()
        let model = model(pbx)
        pbx.threadResult = .success(PbxApiClient.MessagingThread(remoteNumber: "+13035550001", optedOut: false,
                                                                 messages: []))
        await model.open(didId: "d1", number: "+13035550001")
        XCTAssertTrue(model.isThread(didId: "d1", number: "+13035550001"))
        XCTAssertFalse(model.isThread(didId: "d2", number: "+13035550001"))

        pbx.threadResult = .success(PbxApiClient.MessagingThread(remoteNumber: "+13035550001", optedOut: true,
                                                                 messages: []))
        let sent = await model.reply(didId: "d2", to: "+13035550001", body: "Hi")
        XCTAssertFalse(sent)
        XCTAssertEqual(model.error, "This person opted out of texts")
        XCTAssertEqual(pbx.sent.count, 0)
        XCTAssertEqual(pbx.threadAsks.map(\.didId), ["d1", "d2"])
        XCTAssertTrue(model.isThread(didId: "d2", number: "+13035550001"))
    }
}
