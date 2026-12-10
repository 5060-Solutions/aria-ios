import XCTest
@testable import AriaWatch

/// When the unpaired watch asks the iPhone to show its setup card.
final class WatchSetupAskTests: XCTestCase {
    func testAsksWhenUnpairedAndThePhoneIsReachable() {
        var ask = WatchSetupAsk()
        XCTAssertTrue(ask.evaluate(unpaired: true, reachable: true))
    }

    func testAsksOncePerOpening() {
        var ask = WatchSetupAsk()
        XCTAssertTrue(ask.evaluate(unpaired: true, reachable: true))
        XCTAssertFalse(ask.evaluate(unpaired: true, reachable: true))
        ask.becameActive()
        XCTAssertTrue(ask.evaluate(unpaired: true, reachable: true))
    }

    func testWaitsForThePhoneToBeReachable() {
        var ask = WatchSetupAsk()
        XCTAssertFalse(ask.evaluate(unpaired: true, reachable: false))
        XCTAssertTrue(ask.evaluate(unpaired: true, reachable: true))
    }

    func testNeverAsksWhenSetUp() {
        var ask = WatchSetupAsk()
        XCTAssertFalse(ask.evaluate(unpaired: false, reachable: true))
    }

    /// Opened set up, then turned off on the iPhone: the watch does not ask
    /// the iPhone right back.
    func testAnUnpairLaterInTheSameOpeningDoesNotAsk() {
        var ask = WatchSetupAsk()
        XCTAssertFalse(ask.evaluate(unpaired: false, reachable: true))
        XCTAssertFalse(ask.evaluate(unpaired: true, reachable: true))
    }

    func testAFailedSendTriesAgain() {
        var ask = WatchSetupAsk()
        XCTAssertTrue(ask.evaluate(unpaired: true, reachable: true))
        ask.sendFailed()
        XCTAssertTrue(ask.evaluate(unpaired: true, reachable: true))
    }
}
