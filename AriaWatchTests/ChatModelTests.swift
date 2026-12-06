import AriaKit
import XCTest
@testable import AriaWatch

@MainActor
final class ChatModelTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func conversation(_ peer: String, minutesAgo: Double, unread: Int = 0, name: String? = nil,
                              number: String = "102") -> PbxApiClient.ChatConversation {
        PbxApiClient.ChatConversation(
            peerId: peer, extensionNumber: number, displayName: name, lastMessagePreview: "Hello",
            lastMessageAt: now.addingTimeInterval(-minutesAgo * 60), lastMessageFromMe: false, unreadCount: unread)
    }

    private func message(_ id: String, from: String, to: String, minutesAgo: Double, read: Bool = true,
                         body: String = "Hi") -> PbxApiClient.ChatMessage {
        PbxApiClient.ChatMessage(id: id, tenantId: "t1", fromExtensionId: from, toExtensionId: to, body: body,
                                 isRead: read, createdAt: now.addingTimeInterval(-minutesAgo * 60))
    }

    private func model(_ pbx: FakeWatchPBX, ended: @escaping @MainActor () -> Void = {}) -> ChatModel {
        var count = 0
        return ChatModel(pbx: pbx, makeId: { count += 1; return "id-\(count)" }, sessionEnded: ended)
    }

    func testStartsHiddenUntilThePBXAnswers() {
        XCTAssertFalse(model(FakeWatchPBX()).available)
    }

    func testRefreshListsNewestFirst() async {
        let pbx = FakeWatchPBX()
        pbx.chatList = .success([conversation("a", minutesAgo: 90), conversation("b", minutesAgo: 5),
                                 conversation("c", minutesAgo: 30)])
        let model = model(pbx)
        await model.refresh()
        XCTAssertTrue(model.available)
        XCTAssertTrue(model.loaded)
        XCTAssertEqual(model.conversations.map(\.peerId), ["b", "c", "a"])
        XCTAssertNil(model.error)
    }

    func testUnavailableOnA404HidesChatAndDropsWhatItHad() async {
        let pbx = FakeWatchPBX()
        pbx.chatList = .success([conversation("a", minutesAgo: 5)])
        let model = model(pbx)
        await model.refresh()
        XCTAssertTrue(model.available)
        pbx.chatList = .failure(PbxApiClient.ChatUnavailable())
        await model.refresh()
        XCTAssertFalse(model.available)
        XCTAssertTrue(model.conversations.isEmpty)
        XCTAssertNil(model.error)
    }

    func testAFailureKeepsWhatWasShownAndSaysSo() async {
        let pbx = FakeWatchPBX()
        pbx.chatList = .success([conversation("a", minutesAgo: 5)])
        let model = model(pbx)
        await model.refresh()
        pbx.chatList = .failure(URLError(.notConnectedToInternet))
        await model.refresh()
        XCTAssertTrue(model.available)
        XCTAssertEqual(model.conversations.count, 1)
        XCTAssertNotNil(model.error)
    }

    func testFirstFailureDoesNotShowChat() async {
        let pbx = FakeWatchPBX()
        pbx.chatList = .failure(URLError(.timedOut))
        let model = model(pbx)
        await model.refresh()
        XCTAssertFalse(model.available)
        XCTAssertNotNil(model.error)
    }

    func testNameFallsBackToTheExtensionNumber() {
        XCTAssertEqual(ChatModel.name(of: conversation("a", minutesAgo: 1, name: "Sam Ortiz")), "Sam Ortiz")
        XCTAssertEqual(ChatModel.name(of: conversation("a", minutesAgo: 1, name: " ", number: "102")), "102")
    }

    func testOpenLoadsTwentyMessagesOldestFirst() async {
        let pbx = FakeWatchPBX()
        let peer = conversation("p1", minutesAgo: 1)
        pbx.chatThread = .success([message("m3", from: "p1", to: "me", minutesAgo: 1),
                                   message("m1", from: "me", to: "p1", minutesAgo: 30),
                                   message("m2", from: "p1", to: "me", minutesAgo: 10)])
        let model = model(pbx)
        await model.open(peer)
        XCTAssertEqual(pbx.chatThreadAsks.map(\.peerId), ["p1"])
        XCTAssertEqual(pbx.chatThreadAsks.map(\.limit), [20])
        XCTAssertEqual(model.messages.map(\.id), ["m1", "m2", "m3"])
        XCTAssertEqual(model.peer?.peerId, "p1")
    }

    func testOpenMarksIncomingUnreadMessagesRead() async {
        let pbx = FakeWatchPBX()
        pbx.chatList = .success([conversation("p1", minutesAgo: 1, unread: 2)])
        pbx.chatThread = .success([message("m3", from: "p1", to: "me", minutesAgo: 1, read: false),
                                   message("m2", from: "p1", to: "me", minutesAgo: 5, read: false),
                                   message("m1", from: "me", to: "p1", minutesAgo: 9, read: false),
                                   message("m0", from: "p1", to: "me", minutesAgo: 20, read: true)])
        let model = model(pbx)
        await model.refresh()
        await model.open(model.conversations[0])
        XCTAssertEqual(Set(pbx.chatMarkedRead), ["m2", "m3"])
        XCTAssertEqual(model.conversations[0].unreadCount, 0)
    }

    func testFailedMarkReadRevertsTheUnreadCount() async {
        let pbx = FakeWatchPBX()
        pbx.chatList = .success([conversation("p1", minutesAgo: 1, unread: 1)])
        pbx.chatThread = .success([message("m1", from: "p1", to: "me", minutesAgo: 1, read: false)])
        pbx.chatReadFailures = ["m1"]
        let model = model(pbx)
        await model.refresh()
        await model.open(model.conversations[0])
        XCTAssertEqual(pbx.chatMarkedRead, ["m1"])
        XCTAssertEqual(model.conversations[0].unreadCount, 1)
        XCTAssertNil(model.error)
    }

    func testOnlyTheFailedOnesStayUnread() async {
        let pbx = FakeWatchPBX()
        pbx.chatList = .success([conversation("p1", minutesAgo: 1, unread: 3)])
        pbx.chatThread = .success([message("m3", from: "p1", to: "me", minutesAgo: 1, read: false),
                                   message("m2", from: "p1", to: "me", minutesAgo: 2, read: false),
                                   message("m1", from: "p1", to: "me", minutesAgo: 3, read: false)])
        pbx.chatReadFailures = ["m2"]
        let model = model(pbx)
        await model.refresh()
        await model.open(model.conversations[0])
        XCTAssertEqual(model.conversations[0].unreadCount, 1)
    }

    func testOpenFailureShowsAnError() async {
        let pbx = FakeWatchPBX()
        pbx.chatThread = .failure(URLError(.timedOut))
        let model = model(pbx)
        await model.open(conversation("p1", minutesAgo: 1))
        XCTAssertNotNil(model.error)
        XCTAssertTrue(model.messages.isEmpty)
    }

    func testReplySendsAndShowsTheMessage() async {
        let pbx = FakeWatchPBX()
        pbx.chatList = .success([conversation("p1", minutesAgo: 60), conversation("p2", minutesAgo: 10)])
        pbx.chatThread = .success([message("m1", from: "p1", to: "me", minutesAgo: 60)])
        let model = model(pbx)
        await model.refresh()
        let peer = model.conversations[1]
        await model.open(peer)
        let ok = await model.reply("On my way")
        XCTAssertTrue(ok)
        XCTAssertEqual(pbx.chatSent.map(\.peerId), ["p1"])
        XCTAssertEqual(pbx.chatSent.map(\.body), ["On my way"])
        XCTAssertEqual(model.messages.last?.body, "On my way")
        XCTAssertEqual(model.messages.last?.fromExtensionId, "me")
        XCTAssertFalse(model.sending)
        // The conversation moves to the top with the new preview.
        XCTAssertEqual(model.conversations.first?.peerId, "p1")
        XCTAssertEqual(model.conversations.first?.lastMessagePreview, "On my way")
        XCTAssertEqual(model.conversations.first?.lastMessageFromMe, true)
    }

    func testReplyFailureKeepsTheThreadAndShowsAnError() async {
        let pbx = FakeWatchPBX()
        pbx.chatThread = .success([message("m1", from: "p1", to: "me", minutesAgo: 60)])
        pbx.chatSendResult = .failure(URLError(.timedOut))
        let model = model(pbx)
        await model.open(conversation("p1", minutesAgo: 60))
        let ok = await model.reply("Yes")
        XCTAssertFalse(ok)
        XCTAssertNotNil(model.error)
        XCTAssertEqual(model.messages.map(\.id), ["m1"])
        XCTAssertFalse(model.sending)
    }

    func testEmptyAndTooLongAreNotSent() async {
        let pbx = FakeWatchPBX()
        let model = model(pbx)
        await model.open(conversation("p1", minutesAgo: 60))
        let empty = await model.reply("   ")
        XCTAssertFalse(empty)
        let long = await model.reply(String(repeating: "a", count: 1001))
        XCTAssertFalse(long)
        XCTAssertTrue(pbx.chatSent.isEmpty)
        XCTAssertNotNil(model.error)
        let fine = await model.reply(String(repeating: "a", count: 1000))
        XCTAssertTrue(fine)
        XCTAssertNil(model.error)
    }

    func testReplyWithNoThreadOpenIsRefused() async {
        let pbx = FakeWatchPBX()
        let ok = await model(pbx).reply("Hi")
        XCTAssertFalse(ok)
        XCTAssertTrue(pbx.chatSent.isEmpty)
    }

    func testNotSignedInEndsTheSessionAndWipes() async {
        let pbx = FakeWatchPBX()
        pbx.chatList = .success([conversation("p1", minutesAgo: 1)])
        var ended = 0
        let model = model(pbx, ended: { ended += 1 })
        await model.refresh()
        pbx.chatList = .failure(PbxSessionError.notSignedIn)
        await model.refresh()
        XCTAssertEqual(ended, 1)
        XCTAssertTrue(model.conversations.isEmpty)
        XCTAssertFalse(model.available)
    }

    func testWipeForgetsEverything() async {
        let pbx = FakeWatchPBX()
        pbx.chatList = .success([conversation("p1", minutesAgo: 1)])
        pbx.chatThread = .success([message("m1", from: "p1", to: "me", minutesAgo: 1)])
        let model = model(pbx)
        await model.refresh()
        await model.open(model.conversations[0])
        model.wipe()
        XCTAssertFalse(model.available)
        XCTAssertFalse(model.loaded)
        XCTAssertTrue(model.conversations.isEmpty)
        XCTAssertTrue(model.messages.isEmpty)
        XCTAssertNil(model.peer)
        XCTAssertNil(model.error)
    }

    func testAnAnswerThatArrivesAfterAWipeIsDropped() async {
        let pbx = FakeWatchPBX()
        pbx.chatList = .success([conversation("old-account-peer", minutesAgo: 1)])
        let model = model(pbx)
        pbx.onChatList = { model.wipe() }
        await model.refresh()
        XCTAssertTrue(model.conversations.isEmpty)
        XCTAssertFalse(model.available)
    }

    func testAThreadThatArrivesAfterAWipeIsDropped() async {
        let pbx = FakeWatchPBX()
        let peer = conversation("p1", minutesAgo: 1, unread: 1)
        pbx.chatThread = .success([message("m1", from: "p1", to: "me", minutesAgo: 1, read: false)])
        let model = model(pbx)
        pbx.onChatThread = { model.wipe() }
        await model.open(peer)
        XCTAssertTrue(model.messages.isEmpty)
        XCTAssertNil(model.peer)
        XCTAssertTrue(pbx.chatMarkedRead.isEmpty)
    }

    private func threeUnread(_ pbx: FakeWatchPBX) {
        pbx.chatList = .success([conversation("p1", minutesAgo: 1, unread: 3)])
        pbx.chatThread = .success([message("m3", from: "p1", to: "me", minutesAgo: 1, read: false),
                                   message("m2", from: "p1", to: "me", minutesAgo: 2, read: false),
                                   message("m1", from: "p1", to: "me", minutesAgo: 3, read: false)])
    }

    /// A signed-out session ends the mark-read loop at once: one PATCH, one
    /// session end, and the model wiped.
    func testNotSignedInWhileMarkingReadStopsTheLoop() async {
        let pbx = FakeWatchPBX()
        threeUnread(pbx)
        var ended = 0
        let model = model(pbx, ended: { ended += 1 })
        await model.refresh()
        pbx.chatReadError = PbxSessionError.notSignedIn
        await model.open(model.conversations[0])
        XCTAssertEqual(pbx.chatMarkedRead.count, 1)
        XCTAssertEqual(ended, 1)
        XCTAssertTrue(model.conversations.isEmpty)
        XCTAssertNil(model.peer)
    }

    /// The thread's screen going away (its task canceled) stops the loop; the
    /// count shows what the PBX did not confirm.
    func testCanceledOpenStopsMarkingRead() async {
        let pbx = FakeWatchPBX()
        threeUnread(pbx)
        let model = model(pbx)
        await model.refresh()
        pbx.onChatRead = { withUnsafeCurrentTask { $0?.cancel() } }
        let conversation = model.conversations[0]
        let opening = Task { await model.open(conversation) }
        await opening.value
        XCTAssertEqual(pbx.chatMarkedRead.count, 1)
        XCTAssertEqual(model.conversations[0].unreadCount, 2)
    }

    /// Dictation adds a trailing newline: the body is trimmed before it is sent.
    func testReplyIsTrimmed() async {
        let pbx = FakeWatchPBX()
        pbx.chatList = .success([conversation("p1", minutesAgo: 1)])
        let model = model(pbx)
        await model.refresh()
        await model.open(model.conversations[0])
        let ok = await model.reply("  On my way\n")
        XCTAssertTrue(ok)
        XCTAssertEqual(pbx.chatSent.map(\.body), ["On my way"])
        XCTAssertEqual(model.conversations.first?.lastMessagePreview, "On my way")
    }

    func testBlankReplyIsEmpty() async {
        let pbx = FakeWatchPBX()
        pbx.chatList = .success([conversation("p1", minutesAgo: 1)])
        let model = model(pbx)
        await model.refresh()
        await model.open(model.conversations[0])
        let ok = await model.reply(" \n\t ")
        XCTAssertFalse(ok)
        XCTAssertEqual(model.error, "Write a message")
        XCTAssertTrue(pbx.chatSent.isEmpty)
    }

    // MARK: - client_message_id

    private func openThread(_ pbx: FakeWatchPBX) async -> ChatModel {
        pbx.chatThread = .success([message("m1", from: "p1", to: "me", minutesAgo: 60)])
        let model = model(pbx)
        await model.open(conversation("p1", minutesAgo: 60))
        return model
    }

    func testEachMessageGetsAnId() async {
        let pbx = FakeWatchPBX()
        let model = await openThread(pbx)
        _ = await model.reply("One")
        _ = await model.reply("Two")
        XCTAssertEqual(pbx.chatSent.map(\.clientMessageId), ["id-1", "id-2"])
    }

    func testARetryOfAFailedSendReusesTheId() async {
        let pbx = FakeWatchPBX()
        let model = await openThread(pbx)
        pbx.chatSendResult = .failure(URLError(.timedOut))
        _ = await model.reply("Yes")
        pbx.chatSendResult = .success(())
        let ok = await model.reply("Yes")
        XCTAssertTrue(ok)
        XCTAssertEqual(pbx.chatSent.map(\.clientMessageId), ["id-1", "id-1"])
    }

    func testAChangedBodyGetsANewId() async {
        let pbx = FakeWatchPBX()
        let model = await openThread(pbx)
        pbx.chatSendResult = .failure(URLError(.timedOut))
        _ = await model.reply("Yes")
        _ = await model.reply("Yes, on my way")
        XCTAssertEqual(pbx.chatSent.map(\.clientMessageId), ["id-1", "id-2"])
    }

    func testADifferentPeerGetsANewId() async {
        let pbx = FakeWatchPBX()
        let model = await openThread(pbx)
        pbx.chatSendResult = .failure(URLError(.timedOut))
        _ = await model.reply("Yes")
        await model.open(conversation("p2", minutesAgo: 5))
        _ = await model.reply("Yes")
        XCTAssertEqual(pbx.chatSent.map(\.peerId), ["p1", "p2"])
        XCTAssertEqual(pbx.chatSent.map(\.clientMessageId), ["id-1", "id-2"])
    }

    /// An answer from the PBX ends the attempt; the next send is a new message.
    func testASuccessEndsTheAttempt() async {
        let pbx = FakeWatchPBX()
        let model = await openThread(pbx)
        _ = await model.reply("Yes")
        _ = await model.reply("Yes")
        XCTAssertEqual(pbx.chatSent.map(\.clientMessageId), ["id-1", "id-2"])
    }

    func testARefusalEndsTheAttempt() async {
        let pbx = FakeWatchPBX()
        let model = await openThread(pbx)
        for code in [400, 403, 404, 422] {
            pbx.chatSendResult = .failure(PbxApiClient.ApiError.httpError(statusCode: code, message: "no"))
            _ = await model.reply("Yes")
        }
        XCTAssertEqual(pbx.chatSent.map(\.clientMessageId), ["id-1", "id-2", "id-3", "id-4"])
    }

    func testRetryableFailuresKeepTheAttempt() async {
        let pbx = FakeWatchPBX()
        let model = await openThread(pbx)
        let failures: [Error] = [
            URLError(.notConnectedToInternet),
            PbxApiClient.ApiError.httpError(statusCode: 500, message: ""),
            PbxApiClient.ApiError.httpError(statusCode: 502, message: ""),
            PbxApiClient.ApiError.httpError(statusCode: 408, message: ""),
            PbxApiClient.ApiError.httpError(statusCode: 429, message: ""),
            PbxApiClient.ApiError.httpError(statusCode: 401, message: ""),
        ]
        for failure in failures {
            pbx.chatSendResult = .failure(failure)
            _ = await model.reply("Yes")
        }
        XCTAssertEqual(Set(pbx.chatSent.map(\.clientMessageId)), ["id-1"])
        XCTAssertEqual(pbx.chatSent.count, failures.count)
    }

    /// The PBX stored the first send, whose answer was lost: the retry answers
    /// 200 with the original message, which the thread already shows.
    func testARepeatThatAnswersTheOriginalMessageDoesNotDuplicateIt() async {
        let pbx = FakeWatchPBX()
        let model = await openThread(pbx)
        pbx.chatSendResult = .failure(URLError(.timedOut))
        _ = await model.reply("Yes")
        // The thread reloads and now holds the message the PBX stored.
        pbx.chatThread = .success([message("m9", from: "me", to: "p1", minutesAgo: 0, body: "Yes"),
                                   message("m1", from: "p1", to: "me", minutesAgo: 60)])
        await model.open(conversation("p1", minutesAgo: 0))
        pbx.chatSendResult = .success(())
        pbx.chatSentMessageId = "m9"
        let ok = await model.reply("Yes")
        XCTAssertTrue(ok)
        XCTAssertEqual(model.messages.map(\.id), ["m1", "m9"])
        XCTAssertEqual(model.messages.filter { $0.id == "m9" }.count, 1)
    }

    func testWipeClearsTheAttempt() async {
        let pbx = FakeWatchPBX()
        let model = await openThread(pbx)
        pbx.chatSendResult = .failure(URLError(.timedOut))
        _ = await model.reply("Yes")
        model.wipe()
        await model.open(conversation("p1", minutesAgo: 60))
        _ = await model.reply("Yes")
        XCTAssertEqual(pbx.chatSent.map(\.clientMessageId), ["id-1", "id-2"])
    }
}
