import LocalAuthentication
import SwiftUI
import XCTest
@testable import AriaSoftphone

final class FakeAuthenticator: UserAuthenticating {
    var available: AppLockAvailability = .available(.faceID)
    var result: AppLockAuthResult = .success
    private(set) var prompts = 0

    func availability() -> AppLockAvailability { available }

    func authenticate(reason: String) async -> AppLockAuthResult {
        prompts += 1
        return result
    }
}

final class AppLockPolicyTests: XCTestCase {
    func testACallNeverLiftsTheCover() {
        for hasCall in [true, false] {
            XCTAssertNotEqual(
                AppLockPolicy.surface(enabled: true, locked: true, shielded: false, hasCall: hasCall), .none,
                "a call (hasCall: \(hasCall)) uncovered a locked app"
            )
            XCTAssertNotEqual(
                AppLockPolicy.surface(enabled: true, locked: false, shielded: true, hasCall: hasCall), .none
            )
        }
    }

    func testACallGetsItsOwnSurfaceAboveTheCover() {
        XCTAssertEqual(AppLockPolicy.surface(enabled: true, locked: true, shielded: false, hasCall: true), .call)
        XCTAssertEqual(AppLockPolicy.surface(enabled: true, locked: true, shielded: false, hasCall: false), .cover)
    }

    func testTheCoverNeedsTheLockOnAndLockedOrShielded() {
        XCTAssertEqual(AppLockPolicy.surface(enabled: true, locked: false, shielded: true, hasCall: false), .cover)
        XCTAssertEqual(AppLockPolicy.surface(enabled: true, locked: false, shielded: false, hasCall: false), .none)
        XCTAssertEqual(AppLockPolicy.surface(enabled: true, locked: false, shielded: false, hasCall: true), .none)
        XCTAssertEqual(AppLockPolicy.surface(enabled: false, locked: true, shielded: true, hasCall: true), .none)
    }

    func testTheCallScreenOffersNothingThatLeavesTheCall() {
        XCTAssertFalse(CallTargetForm<EmptyView>.offersContacts(onLockedSurface: true))
        XCTAssertTrue(CallTargetForm<EmptyView>.offersContacts(onLockedSurface: false))
    }

    func testABiometryErrorWithAPasscodeIsNotTheEndOfTheLock() {
        for code in [LAError.Code.biometryNotAvailable, .biometryNotEnrolled, .biometryLockout] {
            XCTAssertEqual(LocalAuthenticator.result(for: code, passcodeSet: true), .failed, "\(code)")
            XCTAssertNotEqual(LocalAuthenticator.result(for: code, passcodeSet: true), .unavailable)
        }
        XCTAssertEqual(LocalAuthenticator.result(for: .biometryNotAvailable, passcodeSet: false), .unavailable)
        XCTAssertEqual(LocalAuthenticator.result(for: .passcodeNotSet, passcodeSet: true), .unavailable)
        XCTAssertEqual(LocalAuthenticator.result(for: .userCancel, passcodeSet: true), .canceled)
    }

    func testAwayTimeAgainstTheTimeout() {
        XCTAssertTrue(AppLockPolicy.shouldLock(enabled: true, away: 0, timeout: .immediately, hasCall: false))
        XCTAssertFalse(AppLockPolicy.shouldLock(enabled: true, away: 59, timeout: .oneMinute, hasCall: false))
        XCTAssertTrue(AppLockPolicy.shouldLock(enabled: true, away: 60, timeout: .oneMinute, hasCall: false))
        XCTAssertFalse(AppLockPolicy.shouldLock(enabled: true, away: 10_000, timeout: .oneMinute, hasCall: true))
        XCTAssertFalse(AppLockPolicy.shouldLock(enabled: false, away: 10_000, timeout: .oneMinute, hasCall: false))
    }

    func testImmediatelyDoesNotLockAnAppInUse() {
        XCTAssertFalse(AppLockPolicy.shouldLockWhileIdle(enabled: true, idle: 600, timeout: .immediately, hasCall: false))
        XCTAssertTrue(AppLockPolicy.shouldLockWhileIdle(enabled: true, idle: 301, timeout: .fiveMinutes, hasCall: false))
    }
}

@MainActor
final class AppLockControllerTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite: String!
    private var auth: FakeAuthenticator!
    private var clock = Date(timeIntervalSince1970: 10_000)
    private var call = false

    override func setUp() {
        super.setUp()
        suite = "applock-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        auth = FakeAuthenticator()
        clock = Date(timeIntervalSince1970: 10_000)
        call = false
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private func make() -> AppLockController {
        AppLockController(authenticator: auth, defaults: defaults, now: { self.clock }, hasCall: { self.call })
    }

    func testItIsOffByDefaultAndNeverCovers() {
        let lock = make()
        XCTAssertFalse(lock.isEnabled)
        XCTAssertFalse(lock.covers)
        lock.scenePhaseChanged(.inactive)
        XCTAssertFalse(lock.covers)
    }

    func testTurningItOnNeedsTheOwnerToPass() async {
        let lock = make()
        auth.result = .failed
        let failed = await lock.enable(reason: "r")
        XCTAssertFalse(failed)
        XCTAssertFalse(lock.isEnabled)
        XCTAssertFalse(defaults.bool(forKey: AppLockController.enabledKey))

        auth.result = .success
        let enabled = await lock.enable(reason: "r")
        XCTAssertTrue(enabled)
        XCTAssertTrue(lock.isEnabled)
        XCTAssertFalse(lock.isLocked, "the person just passed the check")
    }

    func testItCannotBeTurnedOnWithoutAPasscode() async {
        auth.available = .unavailable
        let lock = make()
        let enabled = await lock.enable(reason: "r")
        XCTAssertFalse(enabled)
        XCTAssertEqual(auth.prompts, 0)
    }

    func testAColdLaunchStartsLocked() async {
        _ = await make().enable(reason: "r")
        XCTAssertTrue(make().isLocked)
    }

    func testUnlockingNeedsASuccessfulCheck() async {
        _ = await make().enable(reason: "r")
        let lock = make()
        auth.result = .canceled
        await lock.unlock()
        XCTAssertTrue(lock.isLocked)
        auth.result = .failed
        await lock.unlock()
        XCTAssertTrue(lock.isLocked)
        auth.result = .success
        await lock.unlock()
        XCTAssertFalse(lock.isLocked)
    }

    func testLosingTheDeviceCodeTurnsTheLockOffInsteadOfTrappingTheOwner() async {
        _ = await make().enable(reason: "r")
        let lock = make()
        auth.result = .unavailable
        await lock.unlock()
        XCTAssertFalse(lock.isEnabled)
        XCTAssertFalse(lock.isLocked)
    }

    func testReturningAfterTheTimeoutLocks() async {
        let lock = make()
        _ = await lock.enable(reason: "r")
        lock.setTimeout(.oneMinute)
        auth.result = .canceled

        lock.scenePhaseChanged(.inactive)
        lock.scenePhaseChanged(.background)
        XCTAssertFalse(lock.isLocked)
        clock = clock.addingTimeInterval(30)
        lock.scenePhaseChanged(.active)
        XCTAssertFalse(lock.isLocked, "back inside the timeout")
        XCTAssertFalse(lock.covers)

        lock.scenePhaseChanged(.background)
        clock = clock.addingTimeInterval(61)
        lock.scenePhaseChanged(.active)
        XCTAssertTrue(lock.isLocked)
    }

    func testImmediatelyLocksOnLeaving() async {
        let lock = make()
        _ = await lock.enable(reason: "r")
        lock.setTimeout(.immediately)
        lock.scenePhaseChanged(.background)
        XCTAssertTrue(lock.isLocked)
    }

    func testTheAppSwitcherIsCoveredWithoutLocking() async {
        let lock = make()
        _ = await lock.enable(reason: "r")
        lock.scenePhaseChanged(.inactive)
        XCTAssertTrue(lock.covers)
        XCTAssertFalse(lock.isLocked)
        lock.scenePhaseChanged(.active)
        XCTAssertFalse(lock.covers)
    }

    func testIdleRelockHoldsOffDuringACallAndRestartsAfter() async {
        let lock = make()
        _ = await lock.enable(reason: "r")
        lock.setTimeout(.oneMinute)
        call = true
        lock.tick()
        clock = clock.addingTimeInterval(600)
        lock.tick()
        XCTAssertFalse(lock.isLocked, "locked during a call")
        XCTAssertFalse(lock.covers)

        call = false
        lock.tick()
        XCTAssertFalse(lock.isLocked, "the call's end counts as activity")
        clock = clock.addingTimeInterval(61)
        lock.tick()
        XCTAssertTrue(lock.isLocked)
    }

    func testTouchesKeepItUnlocked() async {
        let lock = make()
        _ = await lock.enable(reason: "r")
        lock.setTimeout(.oneMinute)
        for _ in 0..<5 {
            clock = clock.addingTimeInterval(40)
            lock.noteActivity()
            lock.tick()
        }
        XCTAssertFalse(lock.isLocked)
    }

    func testARingingCallDoesNotUncoverALockedApp() async {
        let lock = make()
        _ = await lock.enable(reason: "r")
        let locked = make()
        XCTAssertTrue(locked.covers)
        call = true
        XCTAssertTrue(locked.covers, "anyone who rings the phone must not see the app")
        XCTAssertTrue(locked.isLocked)
        XCTAssertEqual(locked.surface, .call, "the call keeps its own screen above the cover")
    }

    func testTheCallScreenIsReachableWhileLocked() async {
        _ = await make().enable(reason: "r")
        let locked = make()
        call = true
        XCTAssertEqual(locked.surface, .call)
        call = false
        XCTAssertEqual(locked.surface, .cover)
    }

    func testTheTimeoutDefaultsToOneMinuteAndPersists() {
        let lock = make()
        XCTAssertEqual(lock.timeout, .oneMinute)
        lock.setTimeout(.fifteenMinutes)
        XCTAssertEqual(make().timeout, .fifteenMinutes)
        lock.setTimeout(.immediately)
        XCTAssertEqual(make().timeout, .immediately)
    }

    func testTurningItOffClearsTheCover() async {
        let lock = make()
        _ = await lock.enable(reason: "r")
        lock.scenePhaseChanged(.inactive)
        let off = await lock.disable(reason: "r")
        XCTAssertTrue(off)
        XCTAssertFalse(lock.covers)
        XCTAssertFalse(make().isEnabled)
    }

    func testTurningItOffNeedsTheOwnerToPass() async {
        let lock = make()
        _ = await lock.enable(reason: "r")
        for result in [AppLockAuthResult.failed, .canceled] {
            auth.result = result
            let off = await lock.disable(reason: "r")
            XCTAssertFalse(off)
            XCTAssertTrue(lock.isEnabled)
            XCTAssertTrue(defaults.bool(forKey: AppLockController.enabledKey))
        }
        auth.result = .success
        let off = await lock.disable(reason: "r")
        XCTAssertTrue(off)
        XCTAssertFalse(lock.isEnabled)
    }

    func testTurningItOffWithNoPasscodeLeftNeedsNoCheck() async {
        let lock = make()
        _ = await lock.enable(reason: "r")
        auth.result = .unavailable
        let off = await lock.disable(reason: "r")
        XCTAssertTrue(off, "nothing is left to check against")
        XCTAssertFalse(lock.isEnabled)
    }
}
