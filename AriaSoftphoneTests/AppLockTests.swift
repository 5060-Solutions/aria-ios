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
    func testTheCoverNeverCoversACall() {
        for locked in [true, false] {
            for shielded in [true, false] {
                XCTAssertFalse(AppLockPolicy.covers(enabled: true, locked: locked, shielded: shielded, hasCall: true))
            }
        }
    }

    func testTheCoverNeedsTheLockOnAndLockedOrShielded() {
        XCTAssertTrue(AppLockPolicy.covers(enabled: true, locked: true, shielded: false, hasCall: false))
        XCTAssertTrue(AppLockPolicy.covers(enabled: true, locked: false, shielded: true, hasCall: false))
        XCTAssertFalse(AppLockPolicy.covers(enabled: true, locked: false, shielded: false, hasCall: false))
        XCTAssertFalse(AppLockPolicy.covers(enabled: false, locked: true, shielded: true, hasCall: false))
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

    func testALockedAppDoesNotCoverACall() async {
        let lock = make()
        _ = await lock.enable(reason: "r")
        let locked = make()
        XCTAssertTrue(locked.covers)
        call = true
        XCTAssertFalse(locked.covers, "an incoming or active call must stay reachable")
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
        lock.disable()
        XCTAssertFalse(lock.covers)
        XCTAssertFalse(make().isEnabled)
    }
}
