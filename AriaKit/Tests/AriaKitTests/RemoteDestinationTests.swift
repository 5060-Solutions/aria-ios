import XCTest
@testable import AriaKit

final class RemoteDestinationTests: XCTestCase {
    func testStripsFormatting() { XCTAssertEqual(RemoteDestination.normalize("+1 (303) 555-0100"), "+13035550100") }
    func testAcceptsExtension() { XCTAssertEqual(RemoteDestination.normalize("102"), "102") }
    func testStripsTel() { XCTAssertEqual(RemoteDestination.normalize("tel:303.555.0100"), "3035550100") }
    func testRefusesFeatureCode() { XCTAssertNil(RemoteDestination.normalize("*97")) }
    func testRefusesSipUser() { XCTAssertNil(RemoteDestination.normalize("alice")) }
    func testRefusesTooLong() { XCTAssertNil(RemoteDestination.normalize(String(repeating: "1", count: 33))) }
    func testAcceptsLongest() {
        let digits = String(repeating: "1", count: 32)
        XCTAssertEqual(RemoteDestination.normalize("+" + digits), "+" + digits)
    }
    func testRefusesEmpty() { XCTAssertNil(RemoteDestination.normalize("  ")) }
    func testRefusesInnerPlus() { XCTAssertNil(RemoteDestination.normalize("1+2")) }
}
