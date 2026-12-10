import XCTest
@testable import AriaKit

/// The watch asks the iPhone to show its setup card.
final class WatchSetupRequestTests: XCTestCase {
    func testRequestRoundTrips() {
        XCTAssertTrue(WatchSetupRequest.isRequest(WatchSetupRequest.message()))
    }

    func testRequestCarriesNoAccount() {
        XCTAssertEqual(WatchSetupRequest.message().keys.sorted(), ["kind"])
        XCTAssertEqual(WatchSetupRequest.message()["kind"] as? String, "setup-request")
    }

    func testOtherKindsAreNotARequest() throws {
        XCTAssertFalse(WatchSetupRequest.isRequest(try WatchPairingState(generation: 1, paired: false).signedOutMessage()))
        XCTAssertFalse(WatchSetupRequest.isRequest([:]))
    }
}
