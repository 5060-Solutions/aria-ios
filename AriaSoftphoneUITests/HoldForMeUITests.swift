import UIKit
import XCTest

private extension AriaUITestCase {
    func openHoldForMe(file: StaticString = #filePath, line: UInt = #line) {
        element("call.more").tap()
        let item = element("call.holdForMe")
        // SwiftUI exposes the menu item to accessibility as the menu opens.
        // Wait until the menu has finished presenting before tapping the row.
        XCTAssertTrue(item.waitForExistence(timeout: 4), file: file, line: line)
        XCTAssertTrue(item.wait(for: \.isHittable, toEqual: true, timeout: 3), file: file, line: line)
        item.tap()
        XCTAssertTrue(item.waitForNonExistence(timeout: 4), "The menu should close", file: file, line: line)
    }
}

final class HoldForMeUITests: AriaUITestCase {
    func testHoldForMeIsInTheOverflowAndStartsWithTheChosenGreeting() {
        launch("in-call-hold-for-me")
        XCTAssertTrue(element("call.screen").waitForExistence(timeout: 5))
        openHoldForMe()
        XCTAssertTrue(element("holdForMe.greeting.silence").waitForExistence(timeout: 5))
        // The assistant row is enabled once the settings have loaded.
        let assistant = element("holdForMe.greeting.assistant")
        expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: assistant)
        waitForExpectations(timeout: 5)
        let start = element("holdForMe.start")
        XCTAssertTrue(start.waitForExistence(timeout: 5))
        XCTAssertTrue(assistant.isHittable)
        XCTAssertLessThanOrEqual(assistant.frame.maxY, start.frame.minY,
                                 "The last greeting should be visible above Start")
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "hold-greetings"
        shot.lifetime = .keepAlways
        add(shot)
        assistant.tap()
        XCTAssertTrue(assistant.wait(for: \.isSelected, toEqual: true, timeout: 3))
        start.tap()
        XCTAssertTrue(fixtureEvent("holdForMe.started:assistant"))
        XCTAssertTrue(element("holdForMe.start").waitForNonExistence(timeout: 5), "the sheet closes")
    }

    func testStartingWithoutAPickLeavesTheGreetingToThePbx() {
        launch("in-call-hold-for-me")
        XCTAssertTrue(element("call.screen").waitForExistence(timeout: 5))
        openHoldForMe()
        XCTAssertTrue(element("holdForMe.start").waitForExistence(timeout: 5))
        element("holdForMe.start").tap()
        XCTAssertTrue(fixtureEvent("holdForMe.started:default"), "no greeting sent: the saved default applies")
    }

    func testHoldForMeIsHiddenWithoutTheFlag() {
        launch("in-call", extra: ["-FixtureNoHoldForMe"])
        XCTAssertTrue(element("call.screen").waitForExistence(timeout: 5))
        element("call.more").tap()
        XCTAssertTrue(element("call.moveTo").waitForExistence(timeout: 5), "the menu is open")
        XCTAssertFalse(element("call.holdForMe").exists)
    }

    func testTheWaitingCardShowsElapsedAndCancelOffersRejoinOrHangUp() {
        launch("hold-waiting")
        let card = element("holdWait.card")
        XCTAssertTrue(card.waitForExistence(timeout: 5))
        XCTAssertTrue(card.label.contains("12:3"), "elapsed time: \(card.label)")
        element("holdWait.cancel").tap()
        XCTAssertTrue(element("holdWait.hangUp").waitForExistence(timeout: 5))
        element("holdWait.rejoinNow").tap()
        XCTAssertTrue(fixtureEvent("holdForMe.cancelled:rejoin"))
        XCTAssertTrue(card.waitForNonExistence(timeout: 5), "the card goes when the wait ends")
    }

    func testTheWaitingCardIsHiddenWithoutTheFlag() {
        launch("hold-waiting", extra: ["-FixtureNoHoldForMe"])
        XCTAssertTrue(tab(0).waitForExistence(timeout: 5))
        XCTAssertFalse(element("holdWait.card").exists)
    }

    func testTheyreBackShowsTheTranscriptAndStillOnHold() {
        launch("incoming-hold-return")
        XCTAssertTrue(app.staticTexts["They're back — Acme Bank"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Tap to rejoin"].exists)
        XCTAssertTrue(element("holdReturn.transcript").exists)
        element("call.stillOnHold").tap()
        XCTAssertTrue(fixtureEvent("holdForMe.stillOnHold"))
        XCTAssertTrue(element("call.stillOnHold").waitForNonExistence(timeout: 5), "the ringing call ends")
    }

    func testSettingsShowsTheGreetingOnlyWithTheFlag() {
        launch("settings")
        element("settings.menu.calling").tap()
        let picker = element("settings.holdForMeGreeting")
        for _ in 0..<6 where !picker.exists { app.swipeUp() }
        XCTAssertTrue(picker.waitForExistence(timeout: 5), "offered with the flag")
        picker.tap()
        app.buttons["Silence"].firstMatch.tap()
        XCTAssertTrue(fixtureEvent("holdForMe.greeting:silence"))
        app.terminate()

        launch("settings", extra: ["-FixtureNoHoldForMe"])
        element("settings.menu.calling").tap()
        XCTAssertTrue(app.switches["settings.dnd"].firstMatch.waitForExistence(timeout: 5), "Settings is open")
        for _ in 0..<6 { app.swipeUp() }
        XCTAssertFalse(element("settings.holdForMeGreeting").exists, "hidden without the flag")
    }
}

final class HoldForMeLayoutUITests: AriaUITestCase {
    override func tearDown() {
        XCUIDevice.shared.orientation = .portrait
        super.tearDown()
    }

    /// Start holding shows without scrolling, on an iPad on its side too.
    func testStartIsVisibleWithoutScrolling() {
        if UIDevice.current.userInterfaceIdiom == .pad { XCUIDevice.shared.orientation = .landscapeLeft }
        launch("in-call-hold-for-me")
        XCTAssertTrue(element("call.screen").waitForExistence(timeout: 5))
        let start = element("holdForMe.start")
        openHoldForMe()
        XCTAssertTrue(start.waitForExistence(timeout: 5))
        let window = app.windows.firstMatch.frame
        XCTAssertTrue(start.isHittable, "Start can be tapped")
        XCTAssertLessThanOrEqual(start.frame.maxY, window.maxY, "Start is above the bottom edge: \(start.frame) in \(window)")
        XCTAssertGreaterThanOrEqual(start.frame.minY, window.minY)
    }
}
