import XCTest
@testable import AriaKit

final class EmergencyNumbersTests: XCTestCase {
    func testVariants() {
        for d in ["911", "tel:911", "sip:112@pbx", " 9-1-1 ", "999", "000", "SIPS:911;user=phone", "(9).1.1"] {
            XCTAssertTrue(EmergencyNumbers.isEmergency(d), d)
        }
    }

    func testNotEmergency() {
        for d in ["102", "9110", "+19115550100", "*911", "", "+911", "1911"] {
            XCTAssertFalse(EmergencyNumbers.isEmergency(d), d)
        }
    }

    func testTelURLKeepsDigitsOnly() {
        XCTAssertEqual(EmergencyNumbers.telURL(for: "sip:112@pbx")?.absoluteString, "tel:112")
        XCTAssertEqual(EmergencyNumbers.telURL(for: " 9-1-1 ")?.absoluteString, "tel:911")
        XCTAssertNil(EmergencyNumbers.telURL(for: "sip:@pbx"))
    }
}
