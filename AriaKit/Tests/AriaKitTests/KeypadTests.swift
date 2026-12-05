import XCTest
@testable import AriaKit

final class KeypadTests: XCTestCase {
    func testAppends() { XCTAssertEqual(Keypad.append("1", "2"), "12") }

    func testPlusOnlyFirst() {
        XCTAssertEqual(Keypad.append("", "+"), "+")
        XCTAssertEqual(Keypad.append("1", "+"), "1")
    }

    func testStopsAtMax() {
        let full = String(repeating: "1", count: 32)
        XCTAssertEqual(Keypad.append(full, "2"), full)
    }

    func testIgnoresLetters() { XCTAssertEqual(Keypad.append("1", "a"), "1") }

    func testAcceptsStarAndHash() { XCTAssertEqual(Keypad.append(Keypad.append("", "*"), "#"), "*#") }

    func testBackspace() { XCTAssertEqual(Keypad.backspace("123"), "12") }

    func testBackspaceOnEmpty() { XCTAssertEqual(Keypad.backspace(""), "") }
}
