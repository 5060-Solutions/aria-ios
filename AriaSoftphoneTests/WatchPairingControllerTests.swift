import AriaKit
import XCTest
@testable import AriaSoftphone

/// The iPhone side of setting up the Apple Watch: what the phone sends, how it
/// reads the watch's answers, and what unpairing removes.
@MainActor
final class WatchPairingControllerTests: XCTestCase {

    private final class FakeWatchLink: WatchLink {
        var hasWatchApp = true
        var onMessage: (([String: Any]) -> Void)?
        var onStateChange: (() -> Void)?
        var activated = false
        var transfers: [[String: Any]] = []
        var contexts: [[String: Any]] = []
        var updateStateError: Error?
        var canceledTransfers = 0

        func activate() { activated = true }
        func transfer(_ message: [String: Any]) { transfers.append(message) }
        func cancelPendingTransfers() { canceledTransfers += 1 }
        func updateState(_ context: [String: Any]) throws {
            if let updateStateError { throw updateStateError }
            contexts.append(context)
        }

        var lastState: WatchPairingState? {
            contexts.last.flatMap { WatchPairingState.from(context: $0) }
        }
    }

    private final class MemoryStore: WatchPairingStore {
        var generation: Int64 = 0
        var deviceId: String?
        var paired = false
        var pending = false
    }

    private struct OutOfReach: Error {}

    private static let clock: Int64 = 1_765_000_000_000

    private var link: FakeWatchLink!
    private var store: MemoryStore!
    private var unregistered: [String] = []
    private var signedIn = true

    override func setUp() async throws {
        link = FakeWatchLink()
        store = MemoryStore()
        unregistered = []
        signedIn = true
    }

    /// The account the app would read from AccountSettings and the Keychain.
    private func account(_ generation: Int64) -> WatchAccountPayload? {
        guard signedIn else { return nil }
        let settings = AccountSettings(
            username: "1001", domain: "acme.example.com", registrar: "sip.example.com",
            port: 0, transport: "", displayName: "Ada", apiUrl: "https://api.example.com",
            gatewayUrl: "", voicemailNumber: ""
        )
        return WatchPairingController.payload(for: settings, password: "pw", generation: generation)
    }

    private func makeController() -> WatchPairingController {
        WatchPairingController(
            link: link, store: store,
            account: { [unowned self] in self.account($0) },
            unregister: { [unowned self] in self.unregistered.append($0) },
            now: { Self.clock }
        )
    }

    private func result(_ generation: Int64, _ deviceId: String?, _ error: WatchPairError?) throws -> [String: Any] {
        try WatchPairResult(generation: generation, deviceId: deviceId, error: error).message()
    }

    /// Pairs and answers with the watch's device id.
    private func pairedController() throws -> WatchPairingController {
        let controller = makeController()
        controller.pair()
        controller.handle(try result(store.generation, "dev-w", nil))
        XCTAssertEqual(controller.status, .paired)
        return controller
    }

    func testNoWatchAppShowsNoWatch() {
        link.hasWatchApp = false
        let controller = makeController()
        controller.refresh()
        XCTAssertEqual(controller.status, .noWatch)
        controller.pair()
        XCTAssertTrue(link.transfers.isEmpty)
        XCTAssertEqual(controller.status, .noWatch)
    }

    func testPairTransfersPayloadWithNewGeneration() throws {
        store.generation = 5
        let controller = makeController()
        controller.refresh()
        XCTAssertEqual(controller.status, .off)
        controller.pair()

        XCTAssertEqual(link.transfers.count, 1)
        let message = try XCTUnwrap(link.transfers.first)
        XCTAssertEqual(message["kind"] as? String, "pair")
        let payload = try XCTUnwrap(WatchAccountPayload.from(message: message))
        let expected = WatchPairingRules.nextGeneration(previous: 5, nowMillis: Self.clock)
        XCTAssertEqual(payload.generation, expected)
        XCTAssertEqual(store.generation, expected)
        XCTAssertEqual(link.lastState, WatchPairingState(generation: expected, paired: true))
        XCTAssertTrue(store.paired)
        XCTAssertTrue(store.pending)
        XCTAssertEqual(controller.status, .waitingForWatch)
    }

    func testPayloadCarriesTheStoredAccount() throws {
        let controller = makeController()
        controller.pair()
        let payload = try XCTUnwrap(link.transfers.first.flatMap(WatchAccountPayload.from(message:)))
        XCTAssertEqual(payload.apiUrl, "https://api.example.com")
        XCTAssertEqual(payload.tenantDomain, "acme.example.com")
        XCTAssertEqual(payload.extensionNumber, "1001")
        XCTAssertEqual(payload.sipPassword, "pw")
        XCTAssertEqual(payload.sipDomain, "acme.example.com")
        XCTAssertEqual(payload.sipRegistrar, "sip.example.com")
        XCTAssertEqual(payload.sipTransport, "tls")
        XCTAssertEqual(payload.sipPort, 5061)
        XCTAssertEqual(payload.displayName, "Ada")
        XCTAssertNil(payload.voicemailNumber)
    }

    func testPayloadLeavesAnEmptyRegistrarOut() {
        let settings = AccountSettings(
            username: "1001", domain: "acme.example.com", registrar: "", port: 5080,
            transport: "UDP", displayName: "", apiUrl: "https://api.example.com",
            gatewayUrl: "", voicemailNumber: "*97"
        )
        let payload = WatchPairingController.payload(for: settings, password: "pw", generation: 1)
        XCTAssertNil(payload.sipRegistrar)
        XCTAssertEqual(payload.sipTransport, "udp")
        XCTAssertEqual(payload.sipPort, 5080)
        XCTAssertEqual(payload.voicemailNumber, "*97")
    }

    func testResultForCurrentGenerationMarksPaired() throws {
        let controller = makeController()
        controller.pair()
        controller.handle(try result(store.generation, "dev-w", nil))
        XCTAssertEqual(store.deviceId, "dev-w")
        XCTAssertFalse(store.pending)
        XCTAssertTrue(store.paired)
        XCTAssertEqual(controller.status, .paired)
    }

    func testResultForOldGenerationIsIgnored() throws {
        let controller = makeController()
        controller.pair()
        controller.handle(try result(store.generation - 1, "dev-old", nil))
        XCTAssertNil(store.deviceId)
        XCTAssertTrue(store.pending)
        XCTAssertEqual(controller.status, .waitingForWatch)
    }

    func testResultWithErrorShowsFailed() throws {
        let controller = makeController()
        controller.pair()
        controller.handle(try result(store.generation, nil, .signInFailed))
        XCTAssertEqual(controller.status, .failed(.signInFailed))
        XCTAssertFalse(store.paired)
        XCTAssertFalse(store.pending)
        XCTAssertEqual(link.lastState?.paired, false)
    }

    func testPlatformUnsupportedStillPairs() throws {
        let controller = makeController()
        controller.pair()
        controller.handle(try result(store.generation, nil, nil))
        XCTAssertEqual(controller.status, .paired)
        XCTAssertNil(store.deviceId)

        let other = makeController()
        store.pending = true
        other.handle(try result(store.generation, nil, .platformUnsupported))
        XCTAssertEqual(other.status, .paired)
    }

    func testUnpairUnregistersThenPublishesState() async throws {
        let controller = try pairedController()
        let transfers = link.transfers.count
        let g1 = store.generation

        await controller.unpair()

        XCTAssertEqual(unregistered, ["dev-w"])
        let g2 = WatchPairingRules.nextGeneration(previous: g1, nowMillis: Self.clock)
        XCTAssertEqual(link.lastState, WatchPairingState(generation: g2, paired: false))
        XCTAssertEqual(store.generation, g2)
        XCTAssertEqual(link.transfers.count, transfers)
        XCTAssertNil(store.deviceId)
        XCTAssertFalse(store.paired)
        XCTAssertFalse(store.pending)
        XCTAssertEqual(controller.status, .off)
    }

    func testUnpairCancelsAQueuedPairMessage() async {
        let controller = makeController()
        controller.pair()
        XCTAssertEqual(link.canceledTransfers, 0)
        await controller.unpair()
        XCTAssertEqual(link.canceledTransfers, 1)
    }

    func testSignOutCancelsAQueuedPairMessage() {
        let controller = makeController()
        controller.pair()
        controller.signOut(jwt: "", apiUrl: "")
        XCTAssertEqual(link.canceledTransfers, 1)
    }

    func testSwitchStaysOffWhileTheWatchIsBeingRemoved() async throws {
        weak var current: WatchPairingController?
        var statusDuringUnregister: WatchPairingStatus?
        let controller = WatchPairingController(
            link: link, store: store,
            account: { [unowned self] in self.account($0) },
            unregister: { [unowned self] _ in
                // The watch state changes while the server removal is in flight.
                self.link.onStateChange?()
                statusDuringUnregister = current?.status
            },
            now: { Self.clock }
        )
        current = controller
        controller.activate()
        controller.pair()
        controller.handle(try result(store.generation, "dev-w", nil))
        XCTAssertEqual(controller.status, .paired)

        await controller.unpair()

        XCTAssertTrue(store.paired == false)
        XCTAssertEqual(statusDuringUnregister, .off)
        XCTAssertEqual(controller.status, .off)
    }

    func testUnpairWithWatchOutOfReachStillUnregisters() async throws {
        let controller = try pairedController()
        link.updateStateError = OutOfReach()

        await controller.unpair()

        XCTAssertEqual(unregistered, ["dev-w"])
        XCTAssertNil(store.deviceId)
        XCTAssertFalse(store.paired)
        XCTAssertFalse(store.pending)
    }

    func testUnpairWithoutDeviceIdSkipsUnregister() async throws {
        let controller = makeController()
        controller.pair()
        controller.handle(try result(store.generation, nil, nil))

        await controller.unpair()

        XCTAssertTrue(unregistered.isEmpty)
        XCTAssertEqual(link.lastState?.paired, false)
        XCTAssertFalse(store.paired)
    }

    func testWatchSignedOutTurnsSwitchOff() throws {
        let controller = try pairedController()
        let message = try WatchPairingState(generation: store.generation, paired: false).signedOutMessage()
        controller.handle(message)
        XCTAssertEqual(controller.status, .off)
        XCTAssertFalse(store.paired)
        XCTAssertNil(store.deviceId)
    }

    func testWatchSignedOutForOldGenerationIsIgnored() throws {
        let controller = try pairedController()
        let message = try WatchPairingState(generation: store.generation - 1, paired: false).signedOutMessage()
        controller.handle(message)
        XCTAssertEqual(controller.status, .paired)
        XCTAssertTrue(store.paired)
    }

    func testNotSignedInCannotPair() {
        signedIn = false
        let controller = makeController()
        controller.refresh()
        controller.pair()
        XCTAssertEqual(controller.status, .off)
        XCTAssertTrue(link.transfers.isEmpty)
        XCTAssertTrue(link.contexts.isEmpty)
        XCTAssertFalse(store.paired)
    }

    func testSignOutPublishesUnpairedStateAndClearsTheStore() throws {
        let controller = try pairedController()
        let g1 = store.generation

        // An empty API URL: nothing to unregister against, no network.
        controller.signOut(jwt: "", apiUrl: "")

        XCTAssertEqual(link.lastState?.paired, false)
        XCTAssertGreaterThan(link.lastState?.generation ?? 0, g1)
        XCTAssertNil(store.deviceId)
        XCTAssertFalse(store.paired)
        XCTAssertEqual(controller.status, .off)
    }

    func testLaunchWhilePairedShowsPaired() {
        store.paired = true
        store.deviceId = "dev-w"
        link.hasWatchApp = false
        let controller = makeController()
        controller.refresh()
        XCTAssertEqual(controller.status, .paired)
    }

    func testWatchStateChangeRefreshesStatus() {
        link.hasWatchApp = false
        let controller = makeController()
        controller.activate()
        XCTAssertTrue(link.activated)
        XCTAssertEqual(controller.status, .noWatch)
        link.hasWatchApp = true
        link.onStateChange?()
        XCTAssertEqual(controller.status, .off)
    }

    func testMessagesFromTheWatchReachTheController() throws {
        let controller = makeController()
        controller.activate()
        controller.pair()
        link.onMessage?(try result(store.generation, "dev-w", nil))
        XCTAssertEqual(controller.status, .paired)
    }
}
