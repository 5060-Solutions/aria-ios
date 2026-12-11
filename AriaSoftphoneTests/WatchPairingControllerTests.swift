import AriaKit
import XCTest
@testable import AriaSoftphone

/// The iPhone side of setting up the Apple Watch: what the phone sends, how it
/// reads the watch's answers, and what unpairing removes.
@MainActor
final class WatchPairingControllerTests: XCTestCase {

    private final class FakeWatchLink: WatchLink {
        var hasWatchApp = true
        var watchId: String? = "watch-1"
        var onMessage: (([String: Any]) -> Void)?
        var onStateChange: (() -> Void)?
        var activated = false
        var transfers: [[String: Any]] = []
        var contexts: [[String: Any]] = []
        var updateStateError: Error?
        var canceledTransfers = 0
        var onWatchChanged: (() -> Void)?
        var sessionState = WatchSessionState()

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
        var notNowWatchId: String?
        var autoSetUp = true
        var installNotNow = false
        var failedWatchId: String?
        var announcesSetup = false
    }

    private struct OutOfReach: Error {}

    private static let clock: Int64 = 1_765_000_000_000

    private var link: FakeWatchLink!
    private var store: MemoryStore!
    private var unregistered: [String] = []
    /// Unregisters with captured credentials: device id, JWT, API URL.
    private var unregisteredWith: [[String]] = []
    private var onUnregister: (() -> Void)?
    /// What the PBX answers a removal, next first; `.removed` once empty.
    private var outcomes: [UnregisterOutcome] = []
    /// Set to hold a removal in flight until `releaseRemoval` runs.
    private var holdRemovals = false
    private var heldRemoval: CheckedContinuation<Void, Never>?
    /// Removals that have finished.
    private var completedRemovals = 0
    private var defaults: UserDefaults!
    private var suite = ""
    private var queue: WatchRemovalQueue!
    private var signedIn = true
    private var username = "1001"
    private var password = "pw"
    private var registrar = "sip.example.com"

    override func setUp() async throws {
        link = FakeWatchLink()
        store = MemoryStore()
        unregistered = []
        unregisteredWith = []
        onUnregister = nil
        outcomes = []
        holdRemovals = false
        heldRemoval = nil
        completedRemovals = 0
        suite = "WatchPairingControllerTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        signedIn = true
        username = "1001"
        password = "pw"
        registrar = "sip.example.com"
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
    }

    private func settings(username: String = "1001", apiUrl: String = "https://api.example.com") -> AccountSettings {
        AccountSettings(
            username: username, domain: "acme.example.com", registrar: registrar,
            port: 0, transport: "", displayName: "Ada", apiUrl: apiUrl,
            gatewayUrl: "", voicemailNumber: ""
        )
    }

    /// The account the app would read from AccountSettings and the Keychain.
    private func account(_ generation: Int64) -> WatchAccountPayload? {
        guard signedIn else { return nil }
        return WatchPairingController.payload(for: settings(username: username), password: password,
                                              generation: generation)
    }

    private func removal() async -> UnregisterOutcome {
        onUnregister?()
        if holdRemovals {
            await withCheckedContinuation { heldRemoval = $0 }
        }
        completedRemovals += 1
        return outcomes.isEmpty ? .removed : outcomes.removeFirst()
    }

    private func releaseRemoval() {
        // A removal that has not started yet no longer waits.
        holdRemovals = false
        heldRemoval?.resume()
        heldRemoval = nil
    }

    private func makeQueue() -> WatchRemovalQueue {
        WatchRemovalQueue(
            store: PendingDeviceRemovals(defaults: defaults, key: "removals"),
            signedInAccount: { [unowned self] in signedIn ? settings(username: username).watchIdentity : nil },
            backend: .init(
                signedIn: { [unowned self] deviceId, _ in
                    unregistered.append(deviceId)
                    return await removal()
                },
                captured: { [unowned self] deviceId, jwt, apiUrl in
                    unregisteredWith.append([deviceId, jwt, apiUrl])
                    return await removal()
                }),
            after: { _, _ in })
    }

    private func makeController() -> WatchPairingController {
        queue = makeQueue()
        return WatchPairingController(
            link: link, store: store,
            account: { [unowned self] in self.account($0) },
            removals: queue,
            now: { Self.clock }
        )
    }

    private var pendingRemovals: [PendingDeviceRemoval] {
        PendingDeviceRemovals(defaults: defaults, key: "removals").entries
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

    func testOnChangeFiresAfterARefreshAndBeforeUnpairRunsBeforeTheUnregister() async throws {
        let controller = try pairedController()
        var changes = 0
        controller.onChange = { changes += 1 }
        var order: [String] = []
        controller.beforeUnpair = { order.append("before") }
        onUnregister = { order.append("unregister") }
        link.onStateChange = { controller.refresh() }
        link.onStateChange?()
        XCTAssertEqual(changes, 1)
        await controller.unpair()
        await queue.idle()
        XCTAssertEqual(order, ["before", "unregister"])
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

    /// A watch that couldn't reach the PBX keeps its account and tries again:
    /// the switch stays on, nothing unpaired is published, and the footer says why.
    func testNetworkFailureKeepsThePairingPending() throws {
        let controller = makeController()
        controller.pair()
        let generation = store.generation
        let contexts = link.contexts.count
        controller.handle(try result(generation, nil, .network))
        XCTAssertEqual(controller.status, .retrying)
        XCTAssertTrue(store.paired)
        XCTAssertTrue(store.pending)
        XCTAssertEqual(store.generation, generation)
        XCTAssertEqual(link.contexts.count, contexts)
        XCTAssertEqual(link.lastState, WatchPairingState(generation: generation, paired: true))
    }

    /// The watch's retry succeeds later: paired, and the network footer goes.
    func testRetryAfterNetworkFailurePairs() throws {
        let controller = makeController()
        controller.pair()
        controller.handle(try result(store.generation, nil, .network))
        controller.handle(try result(store.generation, "dev-w", nil))
        XCTAssertEqual(controller.status, .paired)
        XCTAssertEqual(store.deviceId, "dev-w")
        XCTAssertFalse(store.pending)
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

    func testUnpairPublishesStateAndRemovesTheDevice() async throws {
        let controller = try pairedController()
        let transfers = link.transfers.count
        let g1 = store.generation

        await controller.unpair()
        await queue.idle()

        XCTAssertEqual(unregistered, ["dev-w"])
        XCTAssertTrue(pendingRemovals.isEmpty)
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

    /// Sign-out clears the phone's credentials at once: it never waits for the PBX.
    func testSignOutDoesNotWaitForTheRemoval() async throws {
        let controller = try pairedController()
        holdRemovals = true

        controller.signOut(jwt: "jwt-old", account: settings().watchIdentity)

        XCTAssertEqual(controller.status, .off)
        XCTAssertFalse(store.paired)
        XCTAssertEqual(link.lastState?.paired, false)
        XCTAssertEqual(completedRemovals, 0)
        XCTAssertEqual(pendingRemovals.map(\.deviceId), ["dev-w"])
        releaseRemoval()
        await queue.idle()
        XCTAssertEqual(completedRemovals, 1)
        XCTAssertTrue(pendingRemovals.isEmpty)
    }

    /// Signed out, so the removal needs the JWT captured at sign-out; once
    /// that is spent it waits for the same account to sign in again.
    func testSignOutRemovalWaitsForTheSameAccount() async throws {
        let controller = try pairedController()
        outcomes = [.retry]
        signedIn = false

        controller.signOut(jwt: "jwt-old", account: settings().watchIdentity)
        await queue.idle()

        XCTAssertEqual(unregisteredWith, [["dev-w", "jwt-old", "https://api.example.com"]])
        XCTAssertEqual(pendingRemovals.map(\.deviceId), ["dev-w"])

        // Another account signs in: its session is not used.
        signedIn = true
        username = "2002"
        queue.retryAll()
        await queue.idle()
        XCTAssertTrue(unregistered.isEmpty)
        XCTAssertEqual(pendingRemovals.map(\.deviceId), ["dev-w"])

        // The same account again.
        username = "1001"
        queue.retryAll()
        await queue.idle()
        XCTAssertEqual(unregistered, ["dev-w"])
        XCTAssertTrue(pendingRemovals.isEmpty)
    }

    func testSignOutCancelsAQueuedPairMessage() {
        let controller = makeController()
        controller.pair()
        controller.signOut(jwt: "", account: settings().watchIdentity)
        XCTAssertEqual(link.canceledTransfers, 1)
    }

    /// The switch is off as soon as the removal is queued, whatever the PBX says.
    func testUnpairDoesNotWaitForTheRemoval() async throws {
        let controller = try pairedController()
        holdRemovals = true

        await controller.unpair()

        XCTAssertEqual(controller.status, .off)
        XCTAssertFalse(store.paired)
        XCTAssertNil(store.deviceId)
        XCTAssertEqual(link.lastState?.paired, false)
        XCTAssertEqual(pendingRemovals.map(\.deviceId), ["dev-w"])
        XCTAssertEqual(completedRemovals, 0)
        releaseRemoval()
        await queue.idle()
        XCTAssertTrue(pendingRemovals.isEmpty)
    }

    /// A gateway that could not be reached keeps the removal for a retry.
    func testUnpairKeepsTheRemovalWhenThePbxSaysRetry() async throws {
        let controller = try pairedController()
        outcomes = [.retry]
        await controller.unpair()
        await queue.idle()
        XCTAssertEqual(pendingRemovals.map(\.deviceId), ["dev-w"])
        XCTAssertEqual(pendingRemovals.first?.account, settings().watchIdentity)

        queue.retryAll()
        await queue.idle()
        XCTAssertEqual(unregistered, ["dev-w", "dev-w"])
        XCTAssertTrue(pendingRemovals.isEmpty)
    }

    func testUnpairWithWatchOutOfReachStillUnregisters() async throws {
        let controller = try pairedController()
        link.updateStateError = OutOfReach()

        await controller.unpair()
        await queue.idle()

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
        await queue.idle()

        XCTAssertTrue(unregistered.isEmpty)
        XCTAssertTrue(pendingRemovals.isEmpty)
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
        controller.signOut(jwt: "", account: settings().watchIdentity)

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
        // With automatic setup on, the watch would be set up at once (WatchAutoSetupTests).
        store.autoSetUp = false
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

    // MARK: - The phone's account changes

    /// A code for another account replaces the signed-in one: the watch is
    /// unpaired, and its device removed with the old account's JWT.
    func testAccountSwitchUnpairsWithTheOldCredentials() async throws {
        let controller = try pairedController()
        let g1 = store.generation
        let removed = expectation(description: "unregistered")
        onUnregister = { removed.fulfill() }
        // The new account is saved by now.
        username = "2002"

        controller.accountReplaced(previous: settings(), previousPassword: "pw", jwt: "jwt-old",
                                   current: settings(username: "2002"), password: "pw2")

        await fulfillment(of: [removed], timeout: 2)
        await queue.idle()
        XCTAssertEqual(unregisteredWith, [["dev-w", "jwt-old", "https://api.example.com"]])
        XCTAssertTrue(unregistered.isEmpty)
        XCTAssertEqual(link.lastState?.paired, false)
        XCTAssertGreaterThan(link.lastState?.generation ?? 0, g1)
        XCTAssertFalse(store.paired)
        XCTAssertNil(store.deviceId)
        XCTAssertEqual(controller.status, .off)
    }

    func testAnotherServerIsAnotherAccount() throws {
        let controller = try pairedController()
        controller.accountReplaced(previous: settings(), previousPassword: "pw", jwt: "jwt-old",
                                   current: settings(apiUrl: "https://other.example.com"), password: "pw")
        XCTAssertEqual(link.lastState?.paired, false)
        XCTAssertFalse(store.paired)
    }

    /// The same account with a new password: the watch gets the new one.
    func testNewPasswordForTheSameAccountPairsAgain() throws {
        let controller = try pairedController()
        let g1 = store.generation
        let transfers = link.transfers.count
        password = "pw2"

        controller.accountReplaced(previous: settings(), previousPassword: "pw", jwt: "jwt-old",
                                   current: settings(), password: "pw2")

        XCTAssertEqual(link.transfers.count, transfers + 1)
        let payload = try XCTUnwrap(link.transfers.last.flatMap(WatchAccountPayload.from(message:)))
        XCTAssertEqual(payload.sipPassword, "pw2")
        XCTAssertGreaterThan(payload.generation, g1)
        XCTAssertEqual(link.lastState, WatchPairingState(generation: payload.generation, paired: true))
        XCTAssertTrue(store.paired)
        XCTAssertEqual(controller.status, .waitingForWatch)
        XCTAssertTrue(unregistered.isEmpty)
        XCTAssertTrue(unregisteredWith.isEmpty)
    }

    func testSameCodeAgainChangesNothing() throws {
        let controller = try pairedController()
        let transfers = link.transfers.count
        let contexts = link.contexts.count
        controller.accountReplaced(previous: settings(), previousPassword: "pw", jwt: "jwt-old",
                                   current: settings(), password: "pw")
        XCTAssertEqual(link.transfers.count, transfers)
        XCTAssertEqual(link.contexts.count, contexts)
        XCTAssertEqual(controller.status, .paired)
    }

    /// The stored SIP server was repaired (it was the tenant domain): the
    /// paired watch is sent the account again, with the new server.
    func testAnUpdatedServerIsSentToThePairedWatch() throws {
        registrar = "acme.example.com"
        let controller = try pairedController()
        let g1 = store.generation
        let transfers = link.transfers.count
        let canceled = link.canceledTransfers
        registrar = "sip.ariaroute.com"

        controller.accountUpdated()

        XCTAssertEqual(link.canceledTransfers, canceled + 1, "a queued pair holds the old server")
        XCTAssertEqual(link.transfers.count, transfers + 1)
        let payload = try XCTUnwrap(link.transfers.last.flatMap(WatchAccountPayload.from(message:)))
        XCTAssertEqual(payload.sipRegistrar, "sip.ariaroute.com")
        XCTAssertGreaterThan(payload.generation, g1)
        XCTAssertTrue(store.paired)
        XCTAssertTrue(unregistered.isEmpty)
        XCTAssertTrue(unregisteredWith.isEmpty)
    }

    func testAnUpdatedServerWithoutAPairedWatchSendsNothing() {
        let controller = makeController()
        controller.accountUpdated()
        XCTAssertTrue(link.transfers.isEmpty)
        XCTAssertTrue(link.contexts.isEmpty)
    }

    func testAnUpdatedServerWhileTheWatchAppIsGoneKeepsThePairing() throws {
        let controller = try pairedController()
        let deviceId = store.deviceId
        let transfers = link.transfers.count
        link.hasWatchApp = false

        controller.accountUpdated()

        XCTAssertEqual(link.transfers.count, transfers)
        XCTAssertTrue(store.paired, "a server repair never signs the watch out")
        XCTAssertEqual(store.deviceId, deviceId)
        XCTAssertTrue(unregistered.isEmpty)
        XCTAssertTrue(unregisteredWith.isEmpty)
    }

    func testAccountChangeWithoutAWatchDoesNothing() {
        let controller = makeController()
        controller.accountReplaced(previous: settings(), previousPassword: "pw", jwt: "jwt-old",
                                   current: settings(username: "2002"), password: "pw2")
        XCTAssertTrue(link.contexts.isEmpty)
        XCTAssertTrue(link.transfers.isEmpty)
    }

    // MARK: - Another watch

    /// The user switched to another Apple Watch: the old one's device goes and
    /// the switch turns off.
    func testWatchSwitchUnpairs() async throws {
        let controller = try pairedController()
        await controller.watchChanged()
        await queue.idle()
        XCTAssertEqual(unregistered, ["dev-w"])
        XCTAssertEqual(link.lastState?.paired, false)
        XCTAssertFalse(store.paired)
        XCTAssertNil(store.deviceId)
        XCTAssertEqual(controller.status, .off)
    }

    func testWatchSwitchReachesTheController() throws {
        let controller = try pairedController()
        let removed = expectation(description: "unregistered")
        onUnregister = { removed.fulfill() }
        controller.activate()
        link.onWatchChanged?()
        wait(for: [removed], timeout: 2)
        XCTAssertEqual(unregistered, ["dev-w"])
    }

    func testWatchSwitchWhileOffDoesNothing() async {
        let controller = makeController()
        await controller.watchChanged()
        XCTAssertTrue(link.contexts.isEmpty)
        XCTAssertTrue(unregistered.isEmpty)
    }

    // MARK: - The watch's sign-in is refused later

    /// The watch's session was refused after it was set up: the switch goes
    /// off with the footer and the watch's device is removed by the phone.
    func testSignInFailedAfterPairingRemovesTheDevice() async throws {
        let controller = try pairedController()
        let removed = expectation(description: "unregistered")
        onUnregister = { removed.fulfill() }
        controller.handle(try result(store.generation, nil, .signInFailed))
        await fulfillment(of: [removed], timeout: 2)
        XCTAssertEqual(unregistered, ["dev-w"])
        XCTAssertEqual(controller.status, .failed(.signInFailed))
        XCTAssertFalse(store.paired)
    }
}
