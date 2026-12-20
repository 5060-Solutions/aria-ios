import UIKit
import XCTest

final class OnboardingUITests: AriaUITestCase {
    func testOnboardingOffersSetupAndFixtureModeAsksForNothing() {
        launch("onboarding")
        let start = element("onboarding.getStarted")
        XCTAssertTrue(start.waitForExistence(timeout: 5))
        assertNoSystemAlert()
        start.tap()
        XCTAssertTrue(element("onboarding.scanQR").waitForExistence(timeout: 3))
        XCTAssertTrue(element("onboarding.link").exists)
        XCTAssertTrue(element("onboarding.manual").exists)
        assertNoSystemAlert()
    }

    func testManualSetupValidatesBeforeSigningIn() {
        launch("onboarding")
        let start = element("onboarding.getStarted")
        XCTAssertTrue(start.waitForExistence(timeout: 5))
        start.tap()
        let manual = element("onboarding.manual")
        XCTAssertTrue(manual.waitForExistence(timeout: 3))
        manual.tap()
        // Skip the permission primer: fixture mode asks for nothing.
        let notNow = element("onboarding.permissions.notNow")
        XCTAssertTrue(notNow.waitForExistence(timeout: 3))
        notNow.tap()
        let signIn = element("manualSetup.signIn")
        XCTAssertTrue(signIn.waitForExistence(timeout: 5))

        // Nothing filled in: the required fields say so, and nothing is sent.
        signIn.tap()
        XCTAssertTrue(element("manualSetup.domain.problem").waitForExistence(timeout: 2))
        XCTAssertTrue(element("manualSetup.extension.problem").exists)
        XCTAssertTrue(element("manualSetup.password.problem").exists)

        let domain = element("manualSetup.domain")
        domain.tap()
        domain.typeText("acme.ariaroute.com")
        let ext = element("manualSetup.extension")
        ext.tap()
        ext.typeText("1001")
        let password = element("manualSetup.password")
        password.tap()
        password.typeText("secret")

        // A cleartext API address is refused.
        element("manualSetup.advanced").tap()
        let api = element("manualSetup.apiUrl")
        XCTAssertTrue(api.waitForExistence(timeout: 2))
        api.tap()
        api.typeText("http://api.acme.example")
        signIn.tap()
        XCTAssertTrue(element("manualSetup.apiUrl.problem").waitForExistence(timeout: 2))
        XCTAssertFalse(element("manualSetup.domain.problem").exists)
        XCTAssertTrue(signIn.exists, "the sheet stays up while the form is invalid")
    }
}

final class NavigationUITests: AriaUITestCase {
    func testEveryTabOpens() {
        launch("dialer")
        XCTAssertTrue(element("dialKey.5").waitForExistence(timeout: 5))
        // The fixture seat texts, so Messages is a tab: five on the iPhone
        // tab bar (Settings opens from the dialer's gear), six sidebar rows
        // on an iPad.
        XCTAssertTrue(tab(4).waitForExistence(timeout: 5), "Messages is there from the first frame")
        XCTAssertEqual(sectionCount(), isSidebarLayout ? 6 : 5)
        for index in (isSidebarLayout ? [1, 2, 3, 4, 5, 0] : [1, 2, 3, 4, 0]) {
            tab(index).tap()
            XCTAssertTrue(tab(index).isSelected || isSidebarLayout, "tab \(index) is selected")
        }
        XCTAssertTrue(element("dialKey.5").waitForExistence(timeout: 2), "back on the dialer")
        assertNoSystemAlert()
    }

    /// A seat with no number to text from has no Messages: four tabs on the
    /// iPhone, five sidebar rows on an iPad.
    func testSeatWithoutAnInboxHasNoMessagesTab() {
        launch("dialer", extra: ["-FixtureNoInbox"])
        XCTAssertTrue(element("dialKey.5").waitForExistence(timeout: 5))
        XCTAssertEqual(sectionCount(hasInbox: false), isSidebarLayout ? 5 : 4)
        XCTAssertFalse(element("sidebar.messages").exists)
        for index in (isSidebarLayout ? [1, 2, 3, 4, 0] : [1, 2, 3, 0]) {
            tab(index, hasInbox: false).tap()
            XCTAssertTrue(tab(index, hasInbox: false).isSelected || isSidebarLayout, "tab \(index) is selected")
        }
        assertNoSystemAlert()
    }

    /// On iPhone, Settings opens from the gear in the dialer's header.
    func testDialerGearOpensSettings() throws {
        launch("dialer")
        XCTAssertTrue(element("dialKey.5").waitForExistence(timeout: 5))
        try XCTSkipIf(isSidebarLayout, "the iPad sidebar has a Settings row instead")
        element("dialer.settings").tap()
        XCTAssertTrue(element("settings.menu.calling").waitForExistence(timeout: 5), "Settings is open")
        XCTAssertTrue(app.searchFields.firstMatch.exists)
        XCTAssertFalse(element("settings.dnd").exists)
    }
}

final class DialerUITests: AriaUITestCase {
    func testDialPadInputAndBackspace() {
        launch("dialer")
        for digit in ["1", "0", "0", "2"] {
            element("dialKey.\(digit)").tap()
        }
        let number = element("dialer.number")
        XCTAssertTrue(number.waitForExistence(timeout: 2))
        XCTAssertEqual(number.value as? String, "1 0 0 2")
    }

    func testVideoAndAudioStayVisibleWhenAnotherDeviceCanPlaceTheCall() {
        launch("dialer", extra: ["-video.enableOneToOne", "YES"])
        XCTAssertTrue(element("dialKey.1").waitForExistence(timeout: 5))
        XCTAssertFalse(element("dialer.video").exists)
        for digit in ["1", "0", "0", "2"] {
            element("dialKey.\(digit)").tap()
        }
        let video = element("dialer.video")
        let audio = element("dialer.call")
        let devices = element("dialer.callFromDevice")
        XCTAssertTrue(devices.waitForExistence(timeout: 5))
        XCTAssertTrue(video.isHittable)
        XCTAssertTrue(audio.isHittable)
        XCTAssertTrue(devices.isHittable)
        XCTAssertFalse(video.frame.intersects(audio.frame))
        XCTAssertFalse(video.frame.intersects(devices.frame))
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "video-dialer"
        shot.lifetime = .keepAlways
        add(shot)
        video.tap()
        XCTAssertTrue(element("call.screen").waitForExistence(timeout: 4))
        assertNoSystemAlert()
    }

    func testAnEmergencyNumberGoesToTheNativeDialerNotVoIP() {
        launch("dialer", extra: ["-video.enableOneToOne", "YES"])
        for digit in ["9", "1", "1"] {
            element("dialKey.\(digit)").tap()
        }
        XCTAssertFalse(element("dialer.video").exists)
        XCTAssertFalse(element("dialer.callFromDevice").exists)
        element("dialer.call").tap()

        let handoff = element("fixture.emergencyHandoff")
        XCTAssertTrue(handoff.waitForExistence(timeout: 3), "911 was handed to tel:")
        XCTAssertEqual(handoff.value as? String, "tel:911")
        XCTAssertFalse(element("call.screen").waitForExistence(timeout: 2), "no VoIP call started")
    }

    func testAnOrdinaryNumberStartsAVoIPCall() {
        launch("dialer")
        for digit in ["1", "0", "0", "2"] {
            element("dialKey.\(digit)").tap()
        }
        XCTAssertFalse(element("dialer.video").exists)
        element("dialer.call").tap()
        XCTAssertTrue(element("call.screen").waitForExistence(timeout: 3))
        XCTAssertFalse(element("fixture.emergencyHandoff").exists)
    }
}

final class CallingSettingsUITests: AriaUITestCase {
    func testSearchOpensCodecsAndBackKeepsTheResults() {
        launch("settings")
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        search.typeText("Opus")
        XCTAssertTrue(element("settings.menu.advanced").waitForExistence(timeout: 3))
        XCTAssertFalse(element("settings.menu.account").exists)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "settings-opus"
        shot.lifetime = .keepAlways
        add(shot)
        search.typeText("\n")
        XCTAssertTrue(element("codec.opus").waitForExistence(timeout: 5))
        app.navigationBars.buttons["BackButton"].firstMatch.tap()
        XCTAssertTrue(element("settings.menu.advanced").waitForExistence(timeout: 3))
        XCTAssertEqual(search.value as? String, "Opus")
        XCTAssertFalse(element("settings.menu.account").exists)
    }

    func testDirectoryPhotoActionsStayCollapsedAndRemovalRequiresConfirmation() {
        launch("settings", extra: ["-FixtureLateDirectory"])
        element("settings.menu.account").tap()
        let edit = element("settings.photo.edit")
        XCTAssertTrue(edit.waitForExistence(timeout: 12))
        XCTAssertFalse(element("settings.photo.remove").exists)
        edit.tap()
        let remove = element("settings.photo.remove")
        XCTAssertTrue(remove.waitForExistence(timeout: 3))
        XCTAssertTrue(element("settings.photo.choose").exists)
        remove.tap()
        XCTAssertTrue(element("settings.photo.confirmRemove").waitForExistence(timeout: 3))
        // Never submit the destructive action or touch the photo library.
    }

    func testAccountKeepsSignOutBehindConfirmation() {
        launch("settings")
        element("settings.menu.account").tap()
        let signOut = element("settings.signOut")
        XCTAssertTrue(signOut.waitForExistence(timeout: 5))
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "settings-account"
        shot.lifetime = .keepAlways
        add(shot)
        signOut.tap()
        XCTAssertTrue(app.alerts.firstMatch.waitForExistence(timeout: 3))
    }

    func testDoNotDisturbToggles() {
        launch("settings")
        element("settings.menu.calling").tap()
        XCTAssertTrue(element("settings.videoCalls").waitForExistence(timeout: 5))
        let dnd = app.switches["settings.dnd"].firstMatch
        XCTAssertTrue(dnd.waitForExistence(timeout: 5))
        let before = dnd.value as? String
        // The switch sits at the trailing edge of the row, about 40 pt in.
        dnd.coordinate(withNormalizedOffset: CGVector(dx: 1 - 40 / dnd.frame.width, dy: 0.5)).tap()
        let changed = NSPredicate { _, _ in (dnd.value as? String) != before }
        wait(for: [expectation(for: changed, evaluatedWith: nil)], timeout: 3)
    }

    func testForwardingShowsAndSetsForwards() {
        launch("forwarding")
        let busy = element("forwarding.busy.destination")
        XCTAssertTrue(busy.waitForExistence(timeout: 5))
        XCTAssertEqual(busy.value as? String, "1000")

        let always = element("forwarding.unconditional.destination")
        always.tap()
        always.typeText("1017")
        let save = element("forwarding.unconditional.save")
        XCTAssertTrue(save.waitForExistence(timeout: 2))
        save.tap()

        let toggle = app.switches["forwarding.unconditional.toggle"].firstMatch
        let on = NSPredicate(format: "value == '1'")
        wait(for: [expectation(for: on, evaluatedWith: toggle)], timeout: 3)
        XCTAssertTrue(element("forwarding.unconditional.remove").exists)
    }
}

final class ConferenceUITests: AriaUITestCase {
    /// The call screen's Merge and Split controls (identifiers `call.merge`
    /// and `call.split`) on the two-call fixture.
    func testMergeThenSplitOnTwoCalls() {
        launch("in-call-two-calls")
        XCTAssertTrue(element("call.screen").waitForExistence(timeout: 5))
        // Merge and Split live in the call screen's overflow menu.
        let more = element("call.more")
        XCTAssertTrue(more.waitForExistence(timeout: 3))
        more.tap()
        let merge = element("call.merge")
        XCTAssertTrue(merge.waitForExistence(timeout: 3), "two connected calls: Merge is offered")
        XCTAssertFalse(element("call.split").exists)
        merge.tap()

        more.tap()
        let split = element("call.split")
        XCTAssertTrue(split.waitForExistence(timeout: 3), "merged: Split is offered")
        XCTAssertFalse(element("call.merge").exists)
        split.tap()

        more.tap()
        XCTAssertTrue(element("call.merge").waitForExistence(timeout: 3), "split: Merge is offered again")
    }
}

final class CallEncryptionUITests: AriaUITestCase {
    /// A call whose media is not encrypted is called out: the amber capsule
    /// (read as "Call not encrypted"), the one-time notice, and the notice
    /// again when the capsule is tapped.
    func testAnUnencryptedCallIsCalledOut() {
        launch("in-call-unencrypted")
        XCTAssertTrue(element("call.screen").waitForExistence(timeout: 5))
        let notice = element("banner.warning")
        XCTAssertTrue(notice.waitForExistence(timeout: 5), "the call connected unencrypted: the notice shows")

        // Once per call: dismissed, it does not come back by itself. Dismissed
        // first, because the warning hides itself after 8 seconds and the
        // checks below can take that long on a busy simulator.
        notice.buttons.firstMatch.tap()
        XCTAssertTrue(notice.waitForNonExistence(timeout: 3))

        let capsule = element("call.notEncrypted")
        XCTAssertTrue(capsule.waitForExistence(timeout: 3))
        XCTAssertTrue(capsule.label.hasPrefix("Call not encrypted"), capsule.label)
        XCTAssertFalse(element("call.encrypted").exists, "never the encrypted look")
        XCTAssertFalse(notice.exists, "the dismissed notice has not come back")

        // The capsule explains it again.
        capsule.tap()
        XCTAssertTrue(notice.waitForExistence(timeout: 3), "tapping the capsule explains")
    }

    func testAnEncryptedCallShowsNoWarning() {
        launch("in-call")
        XCTAssertTrue(element("call.screen").waitForExistence(timeout: 5))
        XCTAssertTrue(element("call.encrypted").waitForExistence(timeout: 5))
        XCTAssertFalse(element("call.notEncrypted").exists)
        XCTAssertFalse(element("banner.warning").exists)
    }

    /// The quality capsule opens the live stats (a sheet on an iPhone, a
    /// popover on an iPad), and Copy stats confirms.
    func testQualityCapsuleOpensLiveStats() {
        launch("in-call")
        let capsule = element("call.quality")
        XCTAssertTrue(capsule.waitForExistence(timeout: 5))
        XCTAssertTrue(capsule.label.hasPrefix("Call quality"), capsule.label)
        capsule.tap()

        for row in ["quality", "codec", "encrypted", "lossIn", "lossOut", "jitter", "packetsPerSecond",
                    "micGaps", "roundTrip", "network", "mediaServer", "duration"] {
            let element = element("callStats.\(row)")
            // Generous: the sheet redraws every second, which slows queries.
            if !element.waitForExistence(timeout: 10) { app.swipeUp() }
            XCTAssertTrue(element.waitForExistence(timeout: 5), "row \(row)")
        }
        let loss = element("callStats.lossIn")
        let next = element("callStats.lossOut")
        XCTAssertLessThanOrEqual(loss.frame.maxY, next.frame.minY + 1)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "call-stats-values"
        shot.lifetime = .keepAlways
        add(shot)
        element("callStats.copy").tap()
        XCTAssertTrue(element("banner.success").waitForExistence(timeout: 10), "copy confirms")
    }
}

final class CallScreenFixesUITests: AriaUITestCase {
    func testTransferAndHangUpFitWithoutScrolling() {
        for (scene, action) in [("in-call", "call.transfer"), ("in-call-two-calls", "call.completeTransfer")] {
            launch(scene)
            let hangUp = element("call.hangUp")
            let transfer = element(action)
            XCTAssertTrue(hangUp.waitForExistence(timeout: 5))
            XCTAssertTrue(transfer.waitForExistence(timeout: 5))
            let window = app.windows.firstMatch.frame
            XCTAssertTrue(window.contains(hangUp.frame) && hangUp.isHittable, scene)
            XCTAssertTrue(window.contains(transfer.frame) && transfer.isHittable, scene)
            // The pinned footer starts 16 pt above Hang Up. Even a
            // partially clipped control can still report as hittable.
            XCTAssertLessThanOrEqual(transfer.frame.maxY, hangUp.frame.minY - 16, scene)
            app.terminate()
        }
    }

    /// The keypad sheet covers the call screen's Hang-up, so End call is in
    /// the sheet: on screen, tappable, and it ends the call.
    func testEndCallIsReachableWithTheKeypadOpen() {
        launch("in-call")
        XCTAssertTrue(element("call.screen").waitForExistence(timeout: 5))
        element("call.keypad").tap()
        let end = element("keypad.endCall")
        XCTAssertTrue(end.waitForExistence(timeout: 5))
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "call-keypad"
        shot.lifetime = .keepAlways
        add(shot)
        XCTAssertTrue(end.isHittable, "End call can be tapped with the keypad open")
        XCTAssertTrue(app.windows.firstMatch.frame.contains(end.frame), "End call is on screen: \(end.frame)")
        end.tap()
        XCTAssertTrue(element("call.screen").waitForNonExistence(timeout: 5), "the call ended")
    }

    /// A caller with no name of their own shows as the number until the
    /// company directory arrives mid-call; then the header names them. On
    /// the ringing screen, where no live stats redraw the screen every second.
    func testTheHeaderNamesTheCallerWhenTheDirectoryArrivesMidCall() {
        launch("incoming-call", extra: ["-FixtureLateDirectory"])
        let name = element("call.name")
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        XCTAssertNotEqual(name.label, "Priya Raman", "no name until the directory arrives")
        let named = expectation(for: NSPredicate(format: "label == %@", "Priya Raman"), evaluatedWith: name)
        wait(for: [named], timeout: 25)
    }

    /// A call the PBX rings back after a failed move says so, under the far
    /// party's name.
    func testACallComingBackSaysSo() {
        launch("incoming-coming-back")
        XCTAssertTrue(element("call.comingBack").waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Your call is coming back"].exists)
        XCTAssertEqual(element("call.name").label, "Priya Raman")
        XCTAssertFalse(app.staticTexts["Incoming call"].exists)
    }

    /// The same once the call is connected.
    func testTheConnectedHeaderNamesTheCallerWhenTheDirectoryArrives() {
        launch("in-call", extra: ["-FixtureLateDirectory"])
        let name = element("call.name")
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        XCTAssertNotEqual(name.label, "Marcus Chen", "no name until the directory arrives")
        let named = expectation(for: NSPredicate(format: "label == %@", "Marcus Chen"), evaluatedWith: name)
        wait(for: [named], timeout: 25)
    }

    /// Copy names this device: "this iPad" on an iPad, never "this iPhone".
    func testCopyNamesThisDevice() {
        launch("connection-sheet")
        let model = UIDevice.current.model
        let detail = app.staticTexts["Calls can reach this \(model)."]
        XCTAssertTrue(detail.waitForExistence(timeout: 5), "the connection sheet names the \(model)")
    }
}
