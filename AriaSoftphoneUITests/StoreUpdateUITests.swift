import XCTest

/// The store-update prompts in fixture mode (`-FixtureUpdateAvailable`,
/// `-FixtureUpdateRequired`): never in the way of a call or an emergency call.
final class StoreUpdateUITests: AriaUITestCase {
    func testTheBannerOffersAnUpdateAndCanBeDismissed() {
        launch("dialer", extra: ["-FixtureUpdateAvailable"])
        let banner = element("update.banner")
        XCTAssertTrue(banner.waitForExistence(timeout: 10))
        XCTAssertTrue(element("update.update").exists)
        element("update.notNow").tap()
        XCTAssertTrue(banner.waitForNonExistence(timeout: 5))
    }

    func testUpdateRequiredCoversTheAppWithNoCall() {
        launch("dialer", extra: ["-FixtureUpdateRequired"])
        XCTAssertTrue(element("update.required").waitForExistence(timeout: 10))
        XCTAssertFalse(element("call.screen").exists)
    }

    func testUpdateRequiredLeavesEmergencyCallsOneTapAway() {
        launch("dialer", extra: ["-FixtureUpdateRequired"])
        XCTAssertTrue(element("update.emergency").waitForExistence(timeout: 10))
        element("update.emergency").tap()
        let number = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'update.emergency.'")).firstMatch
        XCTAssertTrue(number.waitForExistence(timeout: 5))
        number.tap()
        let handoff = element("fixture.emergencyHandoff")
        XCTAssertTrue(handoff.waitForExistence(timeout: 5))
        XCTAssertTrue((handoff.value as? String)?.hasPrefix("tel:") == true)
    }

    func testACallIsNeverBlocked() {
        for scene in ["incoming-call", "in-call"] {
            launch(scene, extra: ["-FixtureUpdateRequired"])
            XCTAssertTrue(element("call.screen").waitForExistence(timeout: 10), scene)
            XCTAssertFalse(element("update.required").exists, scene)
            app.terminate()
        }
    }
}
