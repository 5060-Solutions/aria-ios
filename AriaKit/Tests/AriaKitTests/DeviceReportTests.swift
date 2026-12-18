import XCTest
@testable import AriaKit

final class DeviceReportTests: XCTestCase {
    func testPlainTextPassesThrough() {
        XCTAssertEqual(DeviceReport.sanitize("iPhone 16 Pro"), "iPhone 16 Pro")
        XCTAssertEqual(DeviceReport.sanitize("1.4.2"), "1.4.2")
    }

    func testNonAsciiBecomesSpace() {
        XCTAssertEqual(DeviceReport.sanitize("Jos\u{00E9}\u{2019}s iPhone"), "Jos s iPhone")
        XCTAssertEqual(DeviceReport.sanitize("\u{1F4F1}iPhone"), "iPhone")
    }

    func testParenthesesSemicolonsAndCommasBecomeSpaces() {
        XCTAssertEqual(DeviceReport.sanitize("Watch (Aria)"), "Watch Aria")
        XCTAssertEqual(DeviceReport.sanitize("a;b,c"), "a b c")
        XCTAssertEqual(DeviceReport.sanitize("iPhone17,1"), "iPhone17 1")
    }

    func testControlCharactersBecomeSpaces() {
        XCTAssertEqual(DeviceReport.sanitize("a\u{0}b\tc\nd\u{7F}e"), "a b c d e")
    }

    func testSpacesCollapseAndTrim() {
        XCTAssertEqual(DeviceReport.sanitize("   a    b   "), "a b")
    }

    func testCutToSixtyFourCharacters() throws {
        let long = String(repeating: "a", count: 100)
        XCTAssertEqual(DeviceReport.sanitize(long)?.count, 64)
        // A cut that lands on a space leaves no trailing space.
        let spaced = String(repeating: "a", count: 63) + " bbb"
        XCTAssertEqual(DeviceReport.sanitize(spaced), String(repeating: "a", count: 63))
        XCTAssertEqual(DeviceReport.sanitize(String(repeating: "a", count: 64))?.count, 64)
        XCTAssertEqual(DeviceReport.sanitize(String(repeating: "a", count: 65))?.count, 64)
    }

    func testEmptyResultIsNil() {
        XCTAssertNil(DeviceReport.sanitize(nil))
        XCTAssertNil(DeviceReport.sanitize(""))
        XCTAssertNil(DeviceReport.sanitize("   "))
        XCTAssertNil(DeviceReport.sanitize("\u{00E9}\u{4E2D}(;,)"))
    }

    func testEveryTableNamePassesTheRules() {
        for (machine, name) in DeviceReport.marketingNames {
            XCTAssertEqual(DeviceReport.sanitize(name), name, machine)
            XCTAssertEqual(DeviceReport.Family.of(machine: machine)?.word, name.split(separator: " ").first.map(String.init)
                .flatMap { $0 == "Apple" ? "Apple Watch" : $0 }, machine)
        }
    }

    func testKnownIdentifiersMap() {
        XCTAssertEqual(DeviceReport.model(machine: "iPhone17,1"), "iPhone 16 Pro")
        XCTAssertEqual(DeviceReport.model(machine: "iPhone18,4"), "iPhone Air")
        XCTAssertEqual(DeviceReport.model(machine: "iPad16,6"), "iPad Pro 13-inch M4")
        XCTAssertEqual(DeviceReport.model(machine: "Watch7,5"), "Apple Watch Ultra 2")
    }

    func testUnknownIdentifierFallsBackToFamilyWord() {
        XCTAssertEqual(DeviceReport.model(machine: "iPhone99,9"), "iPhone")
        XCTAssertEqual(DeviceReport.model(machine: "iPad99,1"), "iPad")
        XCTAssertEqual(DeviceReport.model(machine: "Watch99,1"), "Apple Watch")
        XCTAssertNil(DeviceReport.model(machine: "arm64"))
    }

    func testCurrentModelUsesSimulatorIdentifierAndFallback() {
        XCTAssertEqual(DeviceReport.currentModel(environment: ["SIMULATOR_MODEL_IDENTIFIER": "iPhone17,3"],
                                                 machine: "arm64", fallback: .iPhone), "iPhone 16")
        XCTAssertEqual(DeviceReport.currentModel(environment: [:], machine: "arm64", fallback: .appleWatch),
                       "Apple Watch")
        XCTAssertEqual(DeviceReport.currentModel(environment: [:], machine: "iPhone17,2", fallback: .iPhone),
                       "iPhone 16 Pro Max")
    }
}
