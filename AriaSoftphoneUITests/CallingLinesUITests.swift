import XCTest

final class CallingLinesUITests: AriaUITestCase {
    private func keep(_ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    func testOneLineHasAnAddActionInSettingsButNoPicker() {
        launch("dialer")
        XCTAssertTrue(element("dialer.call").waitForExistence(timeout: 6))
        XCTAssertFalse(element("dialer.outgoing").exists)
        keep("one-line")
        launch("settings")
        element("settings.menu.account").tap()
        XCTAssertTrue(element("settings.addAccount").waitForExistence(timeout: 5))
        XCTAssertFalse(element("account.choose.1001").exists)
        keep("add-account")
        element("settings.addAccount").tap()
        XCTAssertTrue(app.sheets.buttons.count >= 3 || app.buttons["Enter Manually"].exists)
    }

    func testIncomingCallHidesBothDomainsAndNamesOnlyTheReceivingLine() {
        let flags = ["-FixtureCallerAddress", "-AppleLanguages", "(en)"]
        launch("incoming-call", extra: flags)
        XCTAssertTrue(element("call.name").waitForExistence(timeout: 6))
        XCTAssertEqual(element("call.name").label, "1002")
        XCTAssertFalse(element("call.line").exists)
        XCTAssertFalse(app.staticTexts.containing(NSPredicate(format: "label CONTAINS '@'")).firstMatch.exists)
        keep("incoming-one-line")
        launch("incoming-call", extra: flags + ["-FixtureTwoAccounts"])
        XCTAssertTrue(element("call.line").waitForExistence(timeout: 6))
        XCTAssertEqual(element("call.name").label, "1002")
        XCTAssertEqual(element("call.line").label, "On Support")
        XCTAssertFalse(app.staticTexts.containing(NSPredicate(format: "label CONTAINS '@'")).firstMatch.exists)
        keep("incoming-on-support")
    }

    func testPrivateCallerStaysPrivateOnTheRingAndInHistory() {
        let flags = ["-FixturePrivateCaller", "-AppleLanguages", "(en)"]
        launch("incoming-call", extra: flags + ["-FixtureTwoAccounts"])
        XCTAssertTrue(element("call.line").waitForExistence(timeout: 6))
        XCTAssertEqual(element("call.name").label, "Unknown caller")
        XCTAssertEqual(element("call.line").label, "On Support")
        XCTAssertFalse(element("dialer.outgoing").exists)
        assertNoCallerAddress()
        keep("incoming-private")

        launch("history", extra: flags + ["-FixtureTwoAccounts"])
        let privateRow = element("history.unavailable")
        XCTAssertTrue(privateRow.waitForExistence(timeout: 6))
        XCTAssertTrue(privateRow.label.contains("Unknown caller"))
        XCTAssertTrue(privateRow.label.contains("Support"))
        XCTAssertTrue(element("history.callable").label.contains("204"))
        assertNoCallerAddress()
        keep("history-private")
        privateRow.tap()
        XCTAssertTrue(element("history.detail.title").waitForExistence(timeout: 5))
        XCTAssertEqual(element("history.detail.title").label, "Unknown caller")
        XCTAssertTrue(app.staticTexts["On Support"].exists)
        XCTAssertFalse(element("history.detail.call").exists)
        assertNoCallerAddress()
        keep("private-details")
    }

    func testReturnMissedCallUsesTheReceivingLineDespiteADifferentSelection() {
        launch("history", extra: ["-FixtureSupportCallback", "-FixtureTwoAccounts", "-AppleLanguages", "(en)"])
        let row = element("history.callable")
        XCTAssertTrue(row.waitForExistence(timeout: 6))
        XCTAssertTrue(row.label.contains("204"))
        XCTAssertTrue(row.label.contains("Support"))
        row.tap()
        let label = element("call.line")
        XCTAssertTrue(label.waitForExistence(timeout: 6))
        XCTAssertEqual(label.label, "From Support · 2085")
        XCTAssertEqual(element("call.name").label, "204")
        assertNoCallerAddress()
        keep("support-callback")
    }

    private func assertNoCallerAddress() {
        for text in ["office.example", "192.0.2.10", "ariaroute.com", "5550142", "0142", "sip:"] {
            let match = app.descendants(matching: .any)
                .matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
            XCTAssertFalse(match.exists, "Unexpected network identity in \(match.debugDescription)")
        }
    }

    func testOutgoingPickerKeepsTheNumberAndPlacesOnChosenLine() {
        launch("dialer-number", extra: ["-FixtureTwoAccounts"])
        let picker = element("dialer.outgoing")
        XCTAssertTrue(picker.waitForExistence(timeout: 6))
        let number = element("dialer.number").label
        XCTAssertTrue(picker.label.contains("1001"))
        picker.tap()
        let option = element("account.choose.2085")
        XCTAssertTrue(option.waitForExistence(timeout: 5))
        XCTAssertTrue(element("account.choose.1001").isSelected)
        keep("choose-line")
        option.tap()
        XCTAssertTrue(option.waitForNonExistence(timeout: 5))
        XCTAssertTrue(picker.label.contains("2085"))
        XCTAssertFalse(picker.label.contains("@"))
        XCTAssertEqual(number, element("dialer.number").label)
        keep("from-2085")
        element("dialer.call").tap()
        let label = element("call.line")
        XCTAssertTrue(label.waitForExistence(timeout: 5))
        XCTAssertTrue(label.label.contains("2085"))
        keep("active-2085")
    }

    func testRemoveSelectedLineReturnsToPrimaryWithNoPicker() {
        launch("settings", extra: ["-FixtureTwoAccounts", "-AppleLanguages", "(en)"])
        element("settings.menu.account").tap()
        let option = element("account.choose.2085")
        XCTAssertTrue(option.waitForExistence(timeout: 5))
        option.tap()
        XCTAssertTrue(option.isSelected)
        keep("manage-lines")
        element("account.options.2085").tap()
        let remove = app.buttons["Remove account"].firstMatch
        XCTAssertTrue(remove.waitForExistence(timeout: 5))
        remove.tap()
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        alert.buttons["Remove account"].tap()
        XCTAssertTrue(option.waitForNonExistence(timeout: 5))
        XCTAssertFalse(element("account.choose.1001").exists)
        XCTAssertTrue(element("settings.addAccount").exists)
    }
}
