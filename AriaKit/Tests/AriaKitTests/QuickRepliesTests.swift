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

    func testChatCountsCharactersNotSegments() {
        XCTAssertNil(QuickReplies.chatProblem(body: String(repeating: "a", count: 1000)))
        XCTAssertEqual(QuickReplies.chatProblem(body: String(repeating: "a", count: 1001)), .tooLong)
        XCTAssertEqual(QuickReplies.chatProblem(body: " \n "), .empty)
        // Not GSM-7, which would be 70 characters a segment in a text.
        XCTAssertNil(QuickReplies.chatProblem(body: String(repeating: "é", count: 600)))
    }
}
