@testable import AriaKit
import XCTest

final class QuickRepliesTests: XCTestCase {
    func testEmptyIsRefused() {
        XCTAssertEqual(QuickReplies.problem(body: "   ", optedOut: false), .empty)
    }

    func testOptedOutIsRefused() {
        XCTAssertEqual(QuickReplies.problem(body: "Hi", optedOut: true), .optedOut)
    }

    func testFourSegmentsIsTooLong() {
        XCTAssertEqual(QuickReplies.problem(body: String(repeating: "a", count: 600), optedOut: false), .tooLong)
    }

    func testThreeSegmentsIsFine() {
        XCTAssertNil(QuickReplies.problem(body: String(repeating: "a", count: 459), optedOut: false))
    }

    func testShortIsFine() {
        XCTAssertNil(QuickReplies.problem(body: "On my way", optedOut: false))
    }
}
