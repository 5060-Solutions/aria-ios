import XCTest

/// Layout checks that need the real screen: what is visible at rest, not
/// what a view model decides. Each test keeps a screenshot of the state it
/// checks (in the result bundle) for review.
final class LayoutUITests: AriaUITestCase {
    // MARK: Lists clear the bottom bar

    func testLastContactIsFullyVisibleAtTheEndOfTheList() {
        launch("contacts")
        assertLastRowClearsTheBottom(name: "contacts-bottom")
    }

    func testLastCallIsFullyVisibleAtTheEndOfTheList() {
        launch("history")
        assertLastRowClearsTheBottom(name: "history-bottom")
    }

    /// Scrolls the screen's list to its end, lets it settle, and checks the
    /// last row comes to rest with room to spare above the tab bar (iPhone)
    /// or the home indicator at the bottom edge (iPad), not tucked against
    /// them.
    private func assertLastRowClearsTheBottom(name: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(app.collectionViews.firstMatch.waitForExistence(timeout: 10), file: file, line: line)
        // On an iPad the sidebar is a list too: the screen's is the wider
        // one (it runs under the sidebar).
        let list = app.collectionViews.allElementsBoundByIndex.max { $0.frame.width < $1.frame.width }!
        for _ in 0..<6 { list.swipeUp(velocity: .fast) }
        // Let the deceleration and the bounce finish.
        Thread.sleep(forTimeInterval: 2)

        let cells = list.cells
        XCTAssertGreaterThan(cells.count, 0, file: file, line: line)
        let last = cells.element(boundBy: cells.count - 1)
        let window = app.windows.firstMatch.frame
        let bar = app.tabBars.firstMatch
        let hasBar = bar.exists && !bar.frame.isEmpty
        let bottom = hasBar ? bar.frame.minY : window.maxY
        // Some air above the bar; at the edge, the 20 pt home indicator too.
        let clearance: CGFloat = hasBar ? 16 : 20 + 16

        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)

        XCTAssertLessThanOrEqual(last.frame.maxY, bottom - clearance,
                                 "the last row (\(last.frame)) comes to rest against or under the bottom bar or edge (\(bottom))",
                                 file: file, line: line)
    }

    // MARK: Fixture scenes

    func testCallWaitingOffersEndOrHoldAndAnswer() {
        launch("call-waiting")
        XCTAssertTrue(element("call.screen").waitForExistence(timeout: 5))
        let holdAndAnswer = element("call.holdAndAnswer")
        XCTAssertTrue(holdAndAnswer.waitForExistence(timeout: 5), "a second call rings over the first")
        XCTAssertTrue(element("call.endAndAnswer").exists)
        holdAndAnswer.tap()
        // Answered: the first call waits on hold in a card above.
        XCTAssertTrue(element("call.more").waitForExistence(timeout: 5))
        XCTAssertFalse(element("call.holdAndAnswer").exists)
        assertNoSystemAlert()
    }

    func testMoveToSheetListsTheOtherOnlineDevices() {
        launch("move-to")
        let devices = app.descendants(matching: .any).matching(identifier: "moveTo.device")
        XCTAssertTrue(devices.firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(devices.count, 2, "the desk phone and the Mac: not this phone, not the offline iPad")
    }

    /// Move to… never covers the call timer: a popover from the overflow at
    /// regular width, a half-height sheet below the caller on an iPhone.
    func testMoveToClearsTheCallTimer() {
        launch("move-to")
        XCTAssertTrue(element("moveTo.device").waitForExistence(timeout: 5))
        let list = element("moveTo.list")
        let timer = element("call.timer")
        XCTAssertTrue(list.exists)
        XCTAssertTrue(timer.exists, "the timer stays on screen")
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "move-to"
        shot.lifetime = .keepAlways
        add(shot)
        XCTAssertFalse(list.frame.intersects(timer.frame),
                       "Move to… (\(list.frame)) covers the call timer (\(timer.frame))")
    }

    /// Move to… on the busiest call screen (a call on hold, a two-line name,
    /// verification and the recording badge) never covers the caller: on an
    /// upright iPad the popover keeps to the room above the avatar, on an
    /// iPhone the sheet starts below the caller block.
    func testMoveToClearsTheCallerOnABusyCallScreen() {
        launch("move-to", extra: ["-FixtureBusyCallScreen"])
        XCTAssertTrue(element("moveTo.device").waitForExistence(timeout: 5))
        let list = element("moveTo.list")
        let caller = element("call.caller")
        XCTAssertTrue(caller.exists)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "move-to-busy"
        shot.lifetime = .keepAlways
        add(shot)
        XCTAssertFalse(list.frame.intersects(caller.frame),
                       "Move to… (\(list.frame)) covers the caller (\(caller.frame))")
    }

    /// The far party's words on a hold-return ring keep to the call's
    /// column, not a band across a wide window.
    func testHoldReturnTranscriptKeepsTheCallColumn() {
        launch("incoming-hold-return")
        let transcript = element("holdReturn.transcript")
        XCTAssertTrue(transcript.waitForExistence(timeout: 5))
        // The call column (560) and its margins, with a point to spare.
        XCTAssertLessThanOrEqual(transcript.frame.width, 601, "the transcript is \(transcript.frame.width) pt wide")
    }

    /// Settings in a wide iPad pane keeps its rows to a readable column, so
    /// a switch stays next to its label.
    func testSettingsKeepToAReadableColumnInAWidePane() throws {
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        launch("settings")
        element("settings.menu.calling").tap()
        let dnd = element("settings.dnd")
        XCTAssertTrue(dnd.waitForExistence(timeout: 5))
        try XCTSkipUnless(isSidebarLayout, "Settings is a sheet at compact width")
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "settings-wide"
        shot.lifetime = .keepAlways
        add(shot)
        XCTAssertLessThanOrEqual(dnd.frame.width, 680, "the Do Not Disturb row is \(dnd.frame.width) pt wide")
        // Centered in the pane beside the sidebar, not pushed to one side.
        let pane = app.windows.firstMatch.frame
        XCTAssertGreaterThan(dnd.frame.minX, pane.minX + 300)
    }

    /// Onboarding's buttons stay button-sized on a wide screen.
    func testOnboardingButtonKeepsItsWidthInAWideWindow() {
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        launch("onboarding")
        let start = element("onboarding.getStarted")
        XCTAssertTrue(start.waitForExistence(timeout: 5))
        XCTAssertLessThanOrEqual(start.frame.width, 480, "Get Started is \(start.frame.width) pt wide")
    }

    /// At regular width the voicemail beside the list starts at the top of
    /// its pane, not halfway down it.
    func testVoicemailDetailStartsAtTheTopOfItsPane() throws {
        launch("voicemail-playing")
        // The list and its detail take a few seconds to come up on an iPad.
        XCTAssertTrue(tab(0).waitForExistence(timeout: 15))
        try skipUnlessSplitPane()
        assertDetailAtTop(element("voicemail.detail.title"))
    }

    /// The same for the call beside the History list.
    func testHistoryDetailStartsAtTheTopOfItsPane() throws {
        launch("history")
        // The list and its detail take a few seconds to come up on an iPad.
        XCTAssertTrue(tab(0).waitForExistence(timeout: 15))
        try skipUnlessSplitPane()
        assertDetailAtTop(element("history.detail.title"))
    }

    /// The detail sits beside the list only at regular width in a pane at
    /// least `ListDetailLayout.minSplitWidth` (700 pt) wide: not on an
    /// iPhone, and not beside the sidebar on an 11-inch iPad upright.
    private func skipUnlessSplitPane() throws {
        try XCTSkipUnless(isSidebarLayout, "the detail pane is beside the list at regular width only")
        let pane = app.windows.firstMatch.frame.maxX - element("sidebar.dialer").frame.maxX
        try XCTSkipUnless(pane >= 700, "a \(pane) pt pane shows the list alone")
    }

    private func assertDetailAtTop(_ title: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(title.waitForExistence(timeout: 5), file: file, line: line)
        let window = app.windows.firstMatch.frame
        // The avatar and the title sit under the navigation title: well up
        // the pane, not around its middle.
        XCTAssertLessThan(title.frame.minY, window.minY + window.height * 0.3,
                          "the detail starts at \(title.frame.minY) in a \(window.height) pt window",
                          file: file, line: line)
    }

    func testMessagesSceneListsTheInbox() {
        launch("messages")
        let rows = app.descendants(matching: .any).matching(identifier: "messages.conversation")
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 5))
        XCTAssertGreaterThan(rows.count, 1)
        assertNoSystemAlert()
    }

    func testMessagesThreadSceneOpensTheConversation() {
        launch("messages-thread")
        XCTAssertTrue(element("thread.call").waitForExistence(timeout: 5))
        assertNoSystemAlert()
    }
}
