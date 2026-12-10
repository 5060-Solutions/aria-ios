import XCTest
@testable import AriaSoftphone

/// An engine that records gateway registrations and token updates. Built
/// without a Rust object (`noPointer`); only the overridden methods may be
/// called.
private final class RecordingEngine: AriaMobileEngine {
    var registrations: [DeviceRegistration] = []
    var pushTokenUpdates: [(deviceId: String, token: String)] = []
    var alertTokenUpdates: [(deviceId: String, token: String?)] = []
    var unregistered: [String] = []
    let unregisteredExpectation: XCTestExpectation?

    init(unregisteredExpectation: XCTestExpectation? = nil) {
        self.unregisteredExpectation = unregisteredExpectation
        super.init(noPointer: NoPointer())
    }

    required init(unsafeFromRawPointer pointer: UnsafeMutableRawPointer) {
        fatalError("not used")
    }

    override func registerDevice(registration: DeviceRegistration) throws -> DeviceRegistrationResponse {
        registrations.append(registration)
        return DeviceRegistrationResponse(deviceId: "gw-new", authToken: "")
    }

    override func updatePushToken(deviceId: String, newToken: String) throws {
        pushTokenUpdates.append((deviceId, newToken))
    }

    override func updateAlertToken(deviceId: String, alertToken: String?) throws {
        alertTokenUpdates.append((deviceId, alertToken))
    }

    override func unregisterDevice(deviceId: String) throws {
        unregistered.append(deviceId)
        unregisteredExpectation?.fulfill()
    }

    override func getActiveCall() -> CallInfo? { nil }
}

/// Production, 2026-12-10: an iPhone was registered with the push gateway
/// with an empty PushKit token and never corrected, so it never rang. A
/// registration must never carry an empty VoIP token, and a token the
/// gateway has not been given must reach it even when PushKit redelivers
/// the one already in the Keychain.
final class PushTokenRegistrationTests: XCTestCase {
    private let sip = SipCredentials(username: "1931", password: "p", domain: "test.ariaroute.com",
                                     registrar: "sip.ariaroute.com", transport: "tls", port: 5061,
                                     authUsername: nil, displayName: "n")
    private var manager: SipEngineManager { .shared }

    override func tearDown() {
        manager.installEngineForTesting(nil, registeredDeviceId: nil)
        super.tearDown()
    }

    // MARK: Which token a registration carries

    func testTheKeychainTokenIsPreferred() {
        XCTAssertEqual(SipEngineManager.voipPushToken(keychain: "kc", inMemory: "mem"), "kc")
    }

    func testAnUnreadableKeychainFallsBackToTheTokenPushKitGaveThisProcess() {
        XCTAssertEqual(SipEngineManager.voipPushToken(keychain: nil, inMemory: "mem"), "mem")
        XCTAssertEqual(SipEngineManager.voipPushToken(keychain: "", inMemory: "mem"), "mem")
    }

    func testNoTokenAnywhereIsNil() {
        XCTAssertNil(SipEngineManager.voipPushToken(keychain: nil, inMemory: nil))
        XCTAssertNil(SipEngineManager.voipPushToken(keychain: "", inMemory: ""))
    }

    func testRegistrationUsesTheTokenItIsGiven() throws {
        let engine = RecordingEngine()
        manager.installEngineForTesting(engine, registeredDeviceId: nil)
        let token = SipEngineManager.voipPushToken(keychain: nil, inMemory: "mem")
        try manager.registerWithGateway(pushToken: token, alertToken: nil, bundleId: "b", sip: sip)
        XCTAssertEqual(engine.registrations.map(\.pushToken), ["mem"])
        XCTAssertEqual(manager.gatewayDeviceId, "gw-new")
        XCTAssertEqual(manager.gatewayPushToken, "mem", "what the gateway was given is remembered")
    }

    func testWithoutATokenTheRegistrationIsDeferredAndTheGatewayNotCalled() {
        let engine = RecordingEngine()
        manager.installEngineForTesting(engine, registeredDeviceId: nil)
        for missing in [nil, ""] as [String?] {
            XCTAssertThrowsError(
                try manager.registerWithGateway(pushToken: missing, alertToken: "alert", bundleId: "b", sip: sip)
            ) { error in
                guard case SipError.awaitingPushToken = error else {
                    return XCTFail("expected awaitingPushToken, got \(error)")
                }
            }
        }
        XCTAssertTrue(engine.registrations.isEmpty)
        XCTAssertNil(manager.gatewayDeviceId)
    }

    func testAMissingAlertTokenDoesNotHoldTheRegistrationBack() throws {
        let engine = RecordingEngine()
        manager.installEngineForTesting(engine, registeredDeviceId: nil)
        try manager.registerWithGateway(pushToken: "tok", alertToken: nil, bundleId: "b", sip: sip)
        XCTAssertEqual(engine.registrations.count, 1)
        XCTAssertNil(engine.registrations.first?.alertToken)
    }

    // MARK: A token PushKit delivers

    func testTheSameTokenIsSentWhenTheGatewayNeverHadIt() throws {
        // An installed phone: registered, nothing known about what the
        // gateway holds (or known to be empty), and PushKit redelivering the
        // token that is already in the Keychain.
        for gatewayHas in [nil, ""] as [String?] {
            let engine = RecordingEngine()
            manager.installEngineForTesting(engine, registeredDeviceId: "gw-a", gatewayPushToken: gatewayHas)
            XCTAssertEqual(try manager.syncPushToken("tok", ensureRegistered: { XCTFail("already registered") }),
                           .updated)
            XCTAssertEqual(engine.pushTokenUpdates.map(\.deviceId), ["gw-a"])
            XCTAssertEqual(engine.pushTokenUpdates.map(\.token), ["tok"])
            XCTAssertEqual(manager.gatewayPushToken, "tok")
        }
    }

    func testTheSameTokenTheGatewayAlreadyHasIsSkipped() throws {
        let engine = RecordingEngine()
        manager.installEngineForTesting(engine, registeredDeviceId: "gw-a", gatewayPushToken: "tok")
        XCTAssertEqual(try manager.syncPushToken("tok", ensureRegistered: { XCTFail("already registered") }),
                       .alreadyCurrent)
        XCTAssertTrue(engine.pushTokenUpdates.isEmpty)
    }

    func testARotatedTokenIsSent() throws {
        let engine = RecordingEngine()
        manager.installEngineForTesting(engine, registeredDeviceId: "gw-a", gatewayPushToken: "old")
        XCTAssertEqual(try manager.syncPushToken("new", ensureRegistered: {}), .updated)
        XCTAssertEqual(engine.pushTokenUpdates.map(\.token), ["new"])
    }

    func testARegistrationThatRacedTheTokenIsCorrected() throws {
        // The launch restore registered (with an older token) while PushKit
        // was delivering this one; `ensureReady` then found the engine
        // registered and did nothing. The token must still reach the gateway.
        let engine = RecordingEngine()
        manager.installEngineForTesting(engine, registeredDeviceId: nil)
        let result = try manager.syncPushToken("new", ensureRegistered: {
            try self.manager.registerWithGateway(pushToken: "old", alertToken: nil, bundleId: "b", sip: self.sip)
        })
        XCTAssertEqual(result, .updated)
        XCTAssertEqual(engine.registrations.map(\.pushToken), ["old"])
        XCTAssertEqual(engine.pushTokenUpdates.map(\.token), ["new"])
        XCTAssertEqual(manager.gatewayPushToken, "new")
    }

    func testARegistrationThatTookTheTokenNeedsNoUpdate() throws {
        let engine = RecordingEngine()
        manager.installEngineForTesting(engine, registeredDeviceId: nil)
        let result = try manager.syncPushToken("tok", ensureRegistered: {
            try self.manager.registerWithGateway(pushToken: "tok", alertToken: nil, bundleId: "b", sip: self.sip)
        })
        XCTAssertEqual(result, .registered)
        XCTAssertTrue(engine.pushTokenUpdates.isEmpty)
    }

    func testNoRegistrationPossibleIsDeferred() throws {
        manager.installEngineForTesting(nil, registeredDeviceId: nil)
        XCTAssertEqual(try manager.syncPushToken("tok", ensureRegistered: {}), .deferred)
    }

    // MARK: Launch repair

    func testLaunchRepairSendsTheTokenOnce() throws {
        let engine = RecordingEngine()
        manager.installEngineForTesting(engine, registeredDeviceId: "gw-a", gatewayPushToken: nil)
        XCTAssertEqual(try manager.repairPushToken("tok"), .updated)
        XCTAssertEqual(try manager.repairPushToken("tok"), .alreadyCurrent)
        XCTAssertEqual(engine.pushTokenUpdates.map(\.token), ["tok"])
    }

    func testLaunchRepairLeavesAnUnregisteredEngineToTheRestore() throws {
        let engine = RecordingEngine()
        manager.installEngineForTesting(engine, registeredDeviceId: nil)
        XCTAssertEqual(try manager.repairPushToken("tok"), .deferred)
        XCTAssertEqual(try manager.repairPushToken(nil), .deferred)
        XCTAssertTrue(engine.pushTokenUpdates.isEmpty)
        XCTAssertTrue(engine.registrations.isEmpty)
    }

    // MARK: Alert token

    func testTheSameAlertTokenIsSentWhenTheGatewayNeverHadIt() throws {
        let engine = RecordingEngine()
        manager.installEngineForTesting(engine, registeredDeviceId: "gw-a", gatewayPushToken: "tok")
        XCTAssertEqual(try manager.syncAlertToken("al", ensureRegistered: {}), .updated)
        XCTAssertEqual(try manager.syncAlertToken("al", ensureRegistered: {}), .alreadyCurrent)
        XCTAssertEqual(engine.alertTokenUpdates.map(\.token), ["al"])
    }

    func testAnAlertTokenThatRacedTheRegistrationIsCorrected() throws {
        let engine = RecordingEngine()
        manager.installEngineForTesting(engine, registeredDeviceId: nil)
        let result = try manager.syncAlertToken("al", ensureRegistered: {
            try self.manager.registerWithGateway(pushToken: "tok", alertToken: nil, bundleId: "b", sip: self.sip)
        })
        XCTAssertEqual(result, .updated)
        XCTAssertEqual(engine.alertTokenUpdates.map(\.token), ["al"])
    }

    // MARK: Sign-out

    func testSignOutForgetsWhatTheGatewayWasGiven() {
        let done = expectation(description: "unregistered")
        let engine = RecordingEngine(unregisteredExpectation: done)
        manager.installEngineForTesting(engine, registeredDeviceId: "gw-a", gatewayPushToken: "tok",
                                        gatewayAlertToken: "al")
        manager.signOut()
        wait(for: [done], timeout: 3)
        XCTAssertNil(manager.gatewayPushToken)
        XCTAssertNil(manager.gatewayAlertToken)
    }

    func testANewEngineForgetsWhatTheGatewayWasGiven() {
        manager.installEngineForTesting(RecordingEngine(), registeredDeviceId: "gw-a", gatewayPushToken: "tok")
        manager.installEngineForTesting(RecordingEngine(), registeredDeviceId: nil)
        XCTAssertNil(manager.gatewayPushToken)
    }
}
