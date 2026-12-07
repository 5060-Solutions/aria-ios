import XCTest
@testable import AriaKit

final class GlanceTests: XCTestCase {
    func testNothingIsEmpty() {
        XCTAssertEqual(GlanceText.short(.init(unreadVoicemail: 0, missedCalls: 0, updatedAt: nil)), "")
    }

    func testSums() {
        XCTAssertEqual(GlanceText.short(.init(unreadVoicemail: 2, missedCalls: 1, updatedAt: nil)), "3")
    }

    func testCaps() {
        XCTAssertEqual(GlanceText.short(.init(unreadVoicemail: 150, missedCalls: 0, updatedAt: nil)), "99+")
        XCTAssertEqual(GlanceText.short(.init(unreadVoicemail: 99, missedCalls: 0, updatedAt: nil)), "99")
        XCTAssertEqual(GlanceText.short(.init(unreadVoicemail: 60, missedCalls: 40, updatedAt: nil)), "99+")
    }

    func testStoredRoundTrips() throws {
        let glance = WatchGlance(unreadVoicemail: 4, missedCalls: 2, updatedAt: Date(timeIntervalSince1970: 1_000))
        XCTAssertEqual(WatchGlance.decode(try XCTUnwrap(glance.encoded())), glance)
    }

    func testUnreadableStoredValueIsEmpty() {
        XCTAssertEqual(WatchGlance.decode(nil), .empty)
        XCTAssertEqual(WatchGlance.decode(Data("nope".utf8)), .empty)
    }

    func testAppGroupMatchesTheEntitlement() {
        XCTAssertEqual(WatchGlance.appGroup, "group.com.solutions5060.aria.watch")
    }

    private func summary(_ voicemail: Int, _ missed: Int) -> String {
        GlanceText.accessibilitySummary(
            .init(unreadVoicemail: voicemail, missedCalls: missed, updatedAt: nil),
            voicemail: { "\($0) unread voicemails" },
            missed: { "\($0) missed calls" },
            none: "nothing new")
    }

    func testSummaryNamesBothParts() {
        XCTAssertEqual(summary(2, 1), "2 unread voicemails, 1 missed calls")
    }

    func testSummaryOmitsAZeroPart() {
        XCTAssertEqual(summary(2, 0), "2 unread voicemails")
        XCTAssertEqual(summary(0, 3), "3 missed calls")
    }

    func testSummaryWhenNothingIsNew() {
        XCTAssertEqual(summary(0, 0), "nothing new")
    }
}
