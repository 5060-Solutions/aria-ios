import XCTest

/// Launches the app in fixture mode (canned data, no network, no engine) on
/// a given scene. Assertions use accessibility identifiers and tab indexes,
/// never visible text, so restyling and localization do not break them.
class AriaUITestCase: XCTestCase {
    var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @discardableResult
    func launch(_ scene: String, extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-UITestMode", "-FixtureScene", scene] + extra
        app.launch()
        self.app = app
        return app
    }

    func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any)[identifier].firstMatch
    }

    /// Whether the app recorded fixture event `name` (what a fixture backend
    /// was asked to do), waiting briefly for it.
    func fixtureEvent(_ name: String, timeout: TimeInterval = 5) -> Bool {
        let marker = element("fixture.holdForMe")
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if marker.exists, let value = marker.value as? String,
               value.split(separator: ",").contains(Substring(name)) { return true }
            Thread.sleep(forTimeInterval: 0.2)
        } while Date() < deadline
        return false
    }

    /// The tab bar's buttons in order: Dialer, History, Contacts, Voicemail
    /// and Messages (the fixture seat has an inbox unless launched with
    /// `-FixtureNoInbox`). Settings is not a tab on iPhone. On an iPad at
    /// regular width the sections are the sidebar's rows instead
    /// (`sidebar.<section>`).
    func tab(_ index: Int, hasInbox: Bool = true) -> XCUIElement {
        if isSidebarLayout { return element("sidebar.\(Self.sections(hasInbox: hasInbox)[index])") }
        return app.tabBars.buttons.element(boundBy: index)
    }

    static func sections(hasInbox: Bool) -> [String] {
        ["dialer", "history", "contacts", "voicemail"] + (hasInbox ? ["messages"] : []) + ["settings"]
    }

    var isSidebarLayout: Bool { app.tabBars.count == 0 }

    /// The sidebar's rows, or the tab bar's buttons.
    func sectionCount(hasInbox: Bool = true) -> Int {
        guard isSidebarLayout else { return app.tabBars.buttons.count }
        return Self.sections(hasInbox: hasInbox).filter { element("sidebar.\($0)").exists }.count
    }

    /// Fails if SpringBoard is showing a permission alert: fixture mode must
    /// never ask for anything.
    func assertNoSystemAlert(file: StaticString = #filePath, line: UInt = #line) {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        XCTAssertFalse(springboard.alerts.firstMatch.waitForExistence(timeout: 2),
                       "a system alert is showing: \(springboard.alerts.firstMatch.label)",
                       file: file, line: line)
    }
}
