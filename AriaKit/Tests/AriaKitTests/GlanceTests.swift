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
}
