import AriaKit
import XCTest
@testable import AriaSoftphone

/// The home-screen card that offers to set up a newly noticed Apple Watch,
/// and when the Settings "Apple Watch" section shows.
@MainActor
final class WatchSetupCardTests: XCTestCase {

    /// A WatchConnectivity session the test drives.
    private final class FakeSession: WatchLink {
        var isPaired = true
        var isWatchAppInstalled = true
        var isActivated = true
        var watchId: String? = "watch-A"
        var onMessage: (([String: Any]) -> Void)?
        var onStateChange: (() -> Void)?
        var onWatchChanged: (() -> Void)?
        var transfers: [[String: Any]] = []

        var hasWatchApp: Bool { isActivated && isPaired && isWatchAppInstalled }
        var sessionState: WatchSessionState {
            WatchSessionState(isPaired: isPaired, isWatchAppInstalled: isWatchAppInstalled,
                              isReachable: true, isActivated: isActivated)
        }

        func activate() {}
        func transfer(_ message: [String: Any]) { transfers.append(message) }
        func updateState(_ context: [String: Any]) throws {}
        func cancelPendingTransfers() {}

        /// WatchConnectivity reports a change.
        func change() { onStateChange?() }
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

    private var session: FakeSession!
    private var signedIn = true
    private var store: MemoryStore!
    private var defaults: UserDefaults!
    private var suite = ""

    override func setUp() async throws {
        session = FakeSession()
        signedIn = true
        store = MemoryStore()
        // These cover the card with automatic setup off; WatchAutoSetupTests covers it on.
        store.autoSetUp = false
        suite = "WatchSetupCardTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
    }

    private func makeController() -> WatchPairingController {
        let removals = WatchRemovalQueue(
            store: PendingDeviceRemovals(defaults: defaults, key: "removals"),
            signedInAccount: { nil },
            backend: .init(signedIn: { _, _ in .removed }, captured: { _, _, _ in .removed }),
            after: { _, _ in })
        let controller = WatchPairingController(
            link: session, store: store,
            account: { [unowned self] generation in
                guard signedIn else { return nil }
                return WatchPairingController.payload(
                    for: AccountSettings(
                        username: "1001", domain: "acme.example.com", registrar: "sip.example.com",
                        port: 0, transport: "", displayName: "Ada", apiUrl: "https://api.example.com",
                        gatewayUrl: "", voicemailNumber: ""),
                    password: "pw", generation: generation)
            },
            removals: removals, now: { 1_765_000_000_000 })
        controller.activate()
        return controller
    }

    private func pairResult(_ controller: WatchPairingController) throws {
        controller.handle(try WatchPairResult(generation: store.generation, deviceId: "dev-w", error: nil).message())
    }

    // MARK: Card visibility

    func testCardOffersSetupForAWatchWithAria() {
        let controller = makeController()
        XCTAssertEqual(controller.setupCard, .offer)
    }

    func testNoCardWithoutAPairedWatch() {
        session.isPaired = false
        XCTAssertNil(makeController().setupCard)
    }

    func testInstallCardWhenAriaIsNotInstalledOnTheWatch() {
        session.isWatchAppInstalled = false
        XCTAssertEqual(makeController().setupCard, .install)
    }

    func testCardAppearsWhenTheWatchAppIsInstalled() {
        session.isWatchAppInstalled = false
        let controller = makeController()
        XCTAssertEqual(controller.setupCard, .install)
        session.isWatchAppInstalled = true
        session.change()
        XCTAssertEqual(controller.setupCard, .offer)
    }

    func testSetUpPairsAndTheCardWaitsForTheWatch() throws {
        let controller = makeController()
        controller.setUpFromCard()
        XCTAssertEqual(session.transfers.count, 1, "Set Up runs the existing pairing")
        XCTAssertEqual(controller.status, .waitingForWatch)
        XCTAssertEqual(controller.setupCard, .waiting)
        try pairResult(controller)
        XCTAssertEqual(controller.status, .paired)
        XCTAssertEqual(controller.setupCard, .done, "The card confirms the setup it started")
        controller.dismissConfirmation()
        XCTAssertNil(controller.setupCard)
    }

    func testNoCardWhenAlreadyPaired() {
        store.paired = true
        store.deviceId = "dev-w"
        XCTAssertNil(makeController().setupCard)
    }

    func testPairingFromSettingsShowsNoWaitingCard() {
        let controller = makeController()
        controller.pair()
        XCTAssertEqual(controller.status, .waitingForWatch)
        XCTAssertNil(controller.setupCard)
    }

    func testFailedSetupOffersAgain() throws {
        let controller = makeController()
        controller.setUpFromCard()
        controller.handle(try WatchPairResult(generation: store.generation, deviceId: nil, error: .signInFailed).message())
        XCTAssertEqual(controller.status, .failed(.signInFailed))
        XCTAssertEqual(controller.setupCard, .offer)
    }

    func testNoCardWithoutAnAccountToSend() {
        signedIn = false
        XCTAssertNil(makeController().setupCard, "Set Up could not do anything")
    }

    // MARK: Not Now

    func testNotNowHidesTheCardForThisWatch() {
        let controller = makeController()
        controller.notNow()
        XCTAssertNil(controller.setupCard)
        XCTAssertEqual(store.notNowWatchId, "watch-A")
        XCTAssertTrue(session.transfers.isEmpty, "Not Now never pairs")
    }

    func testNotNowIsRememberedAcrossLaunches() {
        makeController().notNow()
        XCTAssertNil(makeController().setupCard)
    }

    func testADifferentWatchIsAskedAgain() {
        let controller = makeController()
        controller.notNow()
        session.watchId = "watch-B"
        session.change()
        XCTAssertEqual(controller.setupCard, .offer)
        // And back to the first watch: still not asked.
        session.watchId = "watch-A"
        session.change()
        XCTAssertNil(controller.setupCard)
    }

    func testTurningTheSwitchOffCountsAsNotNow() async throws {
        let controller = makeController()
        controller.pair()
        try pairResult(controller)
        await controller.remove()
        XCTAssertEqual(controller.status, .off)
        XCTAssertNil(controller.setupCard, "The person just turned it off: don't offer it on the home screen")
    }

    func testSigningOutOnTheWatchCountsAsNotNow() throws {
        let controller = makeController()
        controller.setUpFromCard()
        try pairResult(controller)
        controller.handle(try WatchPairingState(generation: store.generation, paired: false).signedOutMessage())
        XCTAssertEqual(controller.status, .off)
        XCTAssertNil(controller.setupCard)
    }

    // MARK: The watch asks

    func testTheWatchAskingShowsTheCardEvenAfterNotNow() {
        let controller = makeController()
        controller.notNow()
        session.onMessage?(WatchSetupRequest.message())
        XCTAssertEqual(controller.setupCard, .offer)
        XCTAssertTrue(session.transfers.isEmpty, "Asking never pairs on its own")
    }

    func testTheWatchAskingWhenPairedChangesNothing() throws {
        let controller = makeController()
        controller.pair()
        try pairResult(controller)
        session.onMessage?(WatchSetupRequest.message())
        XCTAssertNil(controller.setupCard)
        XCTAssertEqual(session.transfers.count, 1)
    }

    func testNotNowAfterTheWatchAskedHidesTheCardAgain() {
        let controller = makeController()
        session.onMessage?(WatchSetupRequest.message())
        controller.notNow()
        XCTAssertNil(controller.setupCard)
    }

    // MARK: Settings section

    func testSettingsSectionSaysNoWatchWithoutOne() {
        session.isPaired = false
        XCTAssertEqual(makeController().section, .noWatch)
    }

    func testSettingsSectionSaysAriaIsNotInstalled() {
        session.isWatchAppInstalled = false
        XCTAssertEqual(makeController().section, .notInstalled)
    }

    func testSettingsSectionReadyForAWatchWithAria() {
        XCTAssertEqual(makeController().section, .ready)
    }

    func testSettingsSectionReadyAfterNotNow() {
        let controller = makeController()
        controller.notNow()
        XCTAssertEqual(controller.section, .ready, "Not Now hides the card, not the setting")
    }

    func testSettingsSectionSetUpWhenPairedEvenWithTheWatchAway() {
        store.paired = true
        store.deviceId = "dev-w"
        session.isPaired = false
        XCTAssertEqual(makeController().section, .setUp)
    }
}
