import AriaKit
import XCTest
@testable import AriaWatch

@MainActor
final class VoicemailModelTests: XCTestCase {
    private func message(_ id: String, at: TimeInterval, read: Bool = false) -> PbxApiClient.VoicemailMessage {
        PbxApiClient.VoicemailMessage(
            id: id, boxId: "b1", callerId: "200", durationSecs: 12, read: read,
            createdAt: Date(timeIntervalSince1970: at), transcription: nil)
    }

    private func loaded(_ messages: [PbxApiClient.VoicemailMessage]) async -> (VoicemailModel, FakeWatchPBX) {
        let pbx = FakeWatchPBX()
        pbx.voicemail = .success(messages)
        let model = VoicemailModel(pbx: pbx, sessionEnded: {})
        await model.refresh()
        return (model, pbx)
    }

    func testNewestFirstAndUnreadCount() async {
        let (model, _) = await loaded([message("m1", at: 100), message("m2", at: 300), message("m3", at: 200, read: true)])
        XCTAssertEqual(model.messages.map(\.id), ["m2", "m3", "m1"])
        XCTAssertEqual(model.unreadCount, 2)
        XCTAssertTrue(model.hasMailbox)
    }

    func testOpenMarksRead() async {
        let (model, pbx) = await loaded([message("m1", at: 100)])
        await model.open("m1")
        XCTAssertEqual(model.unreadCount, 0)
        XCTAssertEqual(pbx.markedRead, ["m1"])
        await model.open("m1")
        XCTAssertEqual(pbx.markedRead, ["m1"], "an already read message is not marked again")
    }

    func testOpeningAnotherMessageClearsAStaleError() async {
        let (model, pbx) = await loaded([message("m1", at: 100), message("m2", at: 200)])
        pbx.markReadResult = .failure(URLError(.notConnectedToInternet))
        await model.open("m1")
        XCTAssertNotNil(model.error)
        pbx.markReadResult = .success(())
        await model.open("m2")
        XCTAssertNil(model.error)
    }

    func testMarkReadFailureReverts() async {
        let (model, pbx) = await loaded([message("m1", at: 100)])
        pbx.markReadResult = .failure(URLError(.notConnectedToInternet))
        await model.open("m1")
        XCTAssertEqual(model.unreadCount, 1)
        XCTAssertNotNil(model.error)
    }

    func testDeleteRemoves() async {
        let (model, pbx) = await loaded([message("m1", at: 100), message("m2", at: 200)])
        let deleted = await model.delete("m1")
        XCTAssertTrue(deleted)
        XCTAssertEqual(model.messages.map(\.id), ["m2"])
        XCTAssertEqual(pbx.deleted, ["m1"])
    }

    func testDeleteFailureKeepsTheMessage() async {
        let (model, pbx) = await loaded([message("m1", at: 100)])
        pbx.deleteResult = .failure(URLError(.timedOut))
        let deleted = await model.delete("m1")
        XCTAssertFalse(deleted)
        XCTAssertEqual(model.messages.count, 1)
        XCTAssertNotNil(model.error)
    }

    func testNoMailboxIsStated() async {
        let pbx = FakeWatchPBX()
        pbx.voicemail = .success(nil)
        let model = VoicemailModel(pbx: pbx, sessionEnded: {})
        await model.refresh()
        XCTAssertFalse(model.hasMailbox)
        XCTAssertTrue(model.messages.isEmpty)
    }

    func testRefusedSignInEndsTheSession() async {
        let pbx = FakeWatchPBX()
        pbx.voicemail = .failure(PbxSessionError.notSignedIn)
        var ended = 0
        let model = VoicemailModel(pbx: pbx, sessionEnded: { ended += 1 })
        await model.refresh()
        XCTAssertEqual(ended, 1)
        XCTAssertNotNil(model.error)
    }
}
