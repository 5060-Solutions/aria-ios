import AriaKit
import XCTest
@testable import AriaSoftphone

/// The Apple Watch state the phone always shows (Settings and the home card)
/// and automatic setup, which is on by default.
@MainActor
final class WatchAutoSetupTests: XCTestCase {

    /// A WatchConnectivity session the test drives.
    private final class FakeSession: WatchLink {
        var isSupported = true
        var isPaired = true
        var isWatchAppInstalled = true
        var isActivated = true
        var watchId: String? = "watch-A"
        var onMessage: (([String: Any]) -> Void)?
        var onStateChange: (() -> Void)?
        var onWatchChanged: (() -> Void)?
        var transfers: [[String: Any]] = []

        var hasWatchApp: Bool { isSupported && isActivated && isPaired && isWatchAppInstalled }
        var sessionState: WatchSessionState {
            WatchSessionState(isPaired: isSupported && isPaired,
                              isWatchAppInstalled: isSupported && isWatchAppInstalled,
                              isReachable: true, isActivated: isSupported && isActivated,
                              isSupported: isSupported)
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
    private var foreground = true
    private var store: MemoryStore!
    private var defaults: UserDefaults!
    private var suite = ""

    override func setUp() async throws {
        session = FakeSession()
        signedIn = true
        foreground = true
        store = MemoryStore()
        suite = "WatchAutoSetupTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
    }

    private func makeController(activate: Bool = true) -> WatchPairingController {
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
            removals: removals, now: { 1_765_000_000_000 },
            isForeground: { [unowned self] in foreground })
        if activate { controller.activate() }
        return controller
    }

    private func pairResult(_ controller: WatchPairingController, error: WatchPairError? = nil) throws {
        controller.handle(try WatchPairResult(generation: store.generation, deviceId: "dev-w", error: error).message())
    }

    // MARK: The default

    func testAutomaticSetupIsOnByDefaultAndForExistingInstalls() {
        let suite = "WatchAutoSetupTests-defaults-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        // An existing install: paired before, no automatic-setup value stored.
        defaults.set(true, forKey: DefaultsWatchPairingStore.Key.paired)
        let store = DefaultsWatchPairingStore(defaults: defaults)
        XCTAssertTrue(store.autoSetUp)
        store.autoSetUp = false
        XCTAssertFalse(DefaultsWatchPairingStore(defaults: defaults).autoSetUp)
        XCTAssertFalse(store.installNotNow)
    }

    // MARK: Automatic setup

    func testAWatchWithAriaIsSetUpWithoutATapInTheForeground() {
        let controller = makeController()
        XCTAssertEqual(session.transfers.count, 1)
        XCTAssertEqual(controller.status, .waitingForWatch)
        XCTAssertEqual(controller.setupCard, .waiting)
        XCTAssertEqual(controller.section, .settingUp)
    }

    func testNothingIsSentBeforeWatchConnectivityIsActive() {
        _ = makeController(activate: false)
        XCTAssertTrue(session.transfers.isEmpty)
    }

    func testTheConfirmationShowsWhenTheWatchFinishes() throws {
        let controller = makeController()
        try pairResult(controller)
        XCTAssertEqual(controller.status, .paired)
        XCTAssertEqual(controller.setupCard, .done)
        XCTAssertEqual(controller.section, .setUp)
        controller.dismissConfirmation()
        XCTAssertNil(controller.setupCard)
    }

    func testNotInTheBackgroundUnlessTheWatchAsks() {
        foreground = false
        let controller = makeController()
        XCTAssertTrue(session.transfers.isEmpty)
        XCTAssertEqual(controller.status, .off)
        session.onMessage?(WatchSetupRequest.message())
        XCTAssertEqual(session.transfers.count, 1, "The watch asked: set it up")
    }

    func testComingToTheForegroundSetsUp() {
        foreground = false
        let controller = makeController()
        XCTAssertTrue(session.transfers.isEmpty)
        foreground = true
        controller.becameActive()
        XCTAssertEqual(session.transfers.count, 1)
    }

    func testInstallingAriaOnTheWatchSetsItUp() {
        session.isWatchAppInstalled = false
        let controller = makeController()
        XCTAssertTrue(session.transfers.isEmpty)
        session.isWatchAppInstalled = true
        session.change()
        XCTAssertEqual(session.transfers.count, 1)
    }

    func testNotWithoutAnAccount() {
        signedIn = false
        let controller = makeController()
        XCTAssertTrue(session.transfers.isEmpty)
        XCTAssertEqual(controller.status, .off)
    }

    func testTheSwitchOffOffersTheCardInstead() {
        store.autoSetUp = false
        let controller = makeController()
        XCTAssertTrue(session.transfers.isEmpty)
        XCTAssertEqual(controller.setupCard, .offer)
        XCTAssertFalse(controller.autoSetUp)
    }

    func testAFailedSetupIsNotRetriedOnItsOwn() throws {
        let controller = makeController()
        try pairResult(controller, error: .signInFailed)
        XCTAssertEqual(controller.status, .failed(.signInFailed))
        controller.becameActive()
        XCTAssertEqual(session.transfers.count, 1)
        XCTAssertEqual(controller.section, .ready)
    }

    func testRemoveTurnsAutomaticSetupOffForThatWatch() async throws {
        let controller = makeController()
        try pairResult(controller)
        await controller.remove()
        controller.becameActive()
        XCTAssertEqual(session.transfers.count, 1, "Removed: not set up again right away")
        XCTAssertEqual(controller.status, .off)
        XCTAssertEqual(controller.section, .ready)
        XCTAssertTrue(controller.autoSetUp, "The switch is for every watch")
        // The watch asking shows the card; it doesn't set up on its own.
        session.onMessage?(WatchSetupRequest.message())
        XCTAssertEqual(session.transfers.count, 1)
        XCTAssertEqual(controller.setupCard, .offer)
    }

    func testNotNowTurnsAutomaticSetupOffForThatWatchOnly() {
        store.autoSetUp = false
        let controller = makeController()
        controller.notNow()
        controller.setAutoSetUp(true)
        XCTAssertEqual(session.transfers.count, 1, "Turning the switch on sets up the watch now")
        XCTAssertNil(store.notNowWatchId)
    }

    func testNotNowKeepsTheWatchFromBeingSetUp() {
        store.notNowWatchId = "watch-A"
        let controller = makeController()
        XCTAssertTrue(session.transfers.isEmpty)
        XCTAssertNil(controller.setupCard)
        // Another watch is set up.
        session.watchId = "watch-B"
        session.change()
        XCTAssertEqual(session.transfers.count, 1)
    }

    func testSigningOutDoesNotSetTheWatchUpAgain() throws {
        let controller = makeController()
        try pairResult(controller)
        // The account is cleared after the sign-out.
        controller.signOut(jwt: "jwt", account: AccountIdentity(apiUrl: "", tenantDomain: "", extensionNumber: ""))
        XCTAssertEqual(session.transfers.count, 1)
        XCTAssertEqual(controller.status, .off)
        signedIn = false
        controller.becameActive()
        XCTAssertEqual(session.transfers.count, 1)
        // The next sign-in sets it up again.
        signedIn = true
        controller.accountAdded()
        XCTAssertEqual(session.transfers.count, 2)
    }

    func testAnotherWatchIsSetUpAfterTheSwitch() async throws {
        let controller = makeController()
        try pairResult(controller)
        session.watchId = "watch-B"
        await controller.watchChanged()
        XCTAssertEqual(session.transfers.count, 2)
        XCTAssertEqual(controller.status, .waitingForWatch)
    }

    func testRemoveWithTheWatchAwayKeepsItFromBeingSetUpWhenItIsBack() async throws {
        let controller = makeController()
        try pairResult(controller)
        session.isPaired = false
        session.watchId = nil
        session.change()
        XCTAssertEqual(controller.section, .setUp)
        await controller.remove()
        session.isPaired = true
        session.watchId = "watch-A"
        session.change()
        XCTAssertEqual(session.transfers.count, 1, "Removed while away: not set up again")
        XCTAssertEqual(store.notNowWatchId, "watch-A")
        // Another watch still is.
        session.watchId = "watch-B"
        session.change()
        XCTAssertEqual(session.transfers.count, 2)
    }

    func testAFailedSetupIsNotRetriedAfterARelaunch() throws {
        let controller = makeController()
        try pairResult(controller, error: .rejected)
        XCTAssertEqual(store.failedWatchId, "watch-A")
        let relaunched = makeController()
        XCTAssertEqual(relaunched.status, .off)
        XCTAssertEqual(session.transfers.count, 1)
        XCTAssertEqual(relaunched.setupCard, .offer, "A tap can still set it up")
        relaunched.setUpFromCard()
        XCTAssertEqual(session.transfers.count, 2)
        XCTAssertNil(store.failedWatchId)
    }

    func testANewAccountTriesAgainAfterAFailure() throws {
        let controller = makeController()
        try pairResult(controller, error: .signInFailed)
        controller.accountAdded()
        XCTAssertEqual(session.transfers.count, 2)
    }

    func testSetUpAfterRemoveLiftsNotNow() async throws {
        let controller = makeController()
        try pairResult(controller)
        await controller.remove()
        controller.pair()
        XCTAssertNil(store.notNowWatchId, "Set up again by a tap: automatic setup applies again")
    }

    func testTheConfirmationSurvivesARelaunch() throws {
        _ = makeController()
        XCTAssertEqual(session.transfers.count, 1)
        let relaunched = makeController()
        XCTAssertEqual(relaunched.setupCard, .waiting)
        relaunched.handle(try WatchPairResult(generation: store.generation, deviceId: "dev-w", error: nil).message())
        XCTAssertEqual(relaunched.setupCard, .done)
    }

    func testAnotherAccountIsSentAfterTheOldOneIsSignedOut() throws {
        let controller = makeController()
        try pairResult(controller)
        let previous = AccountSettings(
            username: "1001", domain: "acme.example.com", registrar: "sip.example.com",
            port: 0, transport: "", displayName: "Ada", apiUrl: "https://api.example.com",
            gatewayUrl: "", voicemailNumber: "")
        var current = previous
        current.username = "1002"
        controller.accountReplaced(previous: previous, previousPassword: "pw", jwt: "jwt",
                                   current: current, password: "pw2")
        XCTAssertEqual(session.transfers.count, 1, "Nothing is sent while the old account signs out")
        controller.accountAdded()
        XCTAssertEqual(session.transfers.count, 2)
        XCTAssertEqual(controller.status, .waitingForWatch)
    }

    // MARK: Settings section

    func testNoSectionWithoutWatchConnectivity() {
        session.isSupported = false
        XCTAssertEqual(makeController().section, .unsupported)
    }

    func testNoWatchPaired() {
        session.isPaired = false
        session.isWatchAppInstalled = false
        session.watchId = nil
        XCTAssertEqual(makeController().section, .noWatch)
    }

    func testPairedWithoutAria() {
        session.isWatchAppInstalled = false
        session.watchId = nil
        XCTAssertEqual(makeController().section, .notInstalled)
    }

    func testReadyWithTheSwitchOff() {
        store.autoSetUp = false
        XCTAssertEqual(makeController().section, .ready)
    }

    func testSetUpFromSettings() throws {
        store.autoSetUp = false
        let controller = makeController()
        controller.pair()
        XCTAssertEqual(controller.section, .settingUp)
        XCTAssertNil(controller.setupCard, "Settings shows its own progress")
        try pairResult(controller)
        XCTAssertEqual(controller.section, .setUp)
        XCTAssertNil(controller.setupCard, "No banner for a setup started in Settings")
    }

    func testSetUpEvenWithTheWatchAway() {
        store.paired = true
        store.deviceId = "dev-w"
        session.isPaired = false
        XCTAssertEqual(makeController().section, .setUp)
    }

    // MARK: Install card

    func testInstallCardWhenAriaIsNotOnTheWatch() {
        session.isWatchAppInstalled = false
        session.watchId = nil
        XCTAssertEqual(makeController().setupCard, .install)
    }

    func testNoInstallCardWithoutAWatchOrAnAccount() {
        session.isPaired = false
        session.isWatchAppInstalled = false
        XCTAssertNil(makeController().setupCard)
        session.isPaired = true
        signedIn = false
        XCTAssertNil(makeController().setupCard)
    }

    func testNotNowHidesTheInstallCard() {
        session.isWatchAppInstalled = false
        session.watchId = nil
        let controller = makeController()
        controller.notNowInstall()
        XCTAssertNil(controller.setupCard)
        XCTAssertTrue(store.installNotNow)
        XCTAssertEqual(controller.section, .notInstalled, "Settings still says what to do")
        // Installing Aria later still sets the watch up.
        session.isWatchAppInstalled = true
        session.watchId = "watch-A"
        session.change()
        XCTAssertEqual(session.transfers.count, 1)
    }

    // MARK: Strings

    /// Every Apple Watch string on the phone has German, Spanish and French
    /// values, and none of them landed under the wrong language.
    func testWatchStringsAreTranslated() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../AriaSoftphone/Resources/Localizable.xcstrings").standardized
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let strings = try XCTUnwrap(root["strings"] as? [String: Any])
        let keys = [
            "Set Up Watches Automatically", "No Apple Watch paired", "Apple Watch paired, Aria not installed",
            "Apple Watch ready", "Setting up…", "Set up on Apple Watch", "Open Watch App",
            "Install Aria from the Watch app on your iPhone.", "Get Aria on your Apple Watch",
            "Install it from the Watch app on your iPhone.", "Aria is set up on your Apple Watch.", "OK",
            "Not Now", "Set Up", "Remove",
        ]
        let notGerman = CharacterSet(charactersIn: "áéíóúñ¿¡’")
        let notSpanish = CharacterSet(charactersIn: "äöüß„“’")
        for key in keys {
            let entry = try XCTUnwrap(strings[key] as? [String: Any], key)
            let localizations = try XCTUnwrap(entry["localizations"] as? [String: Any], key)
            var values: [String: String] = [:]
            for language in ["de", "es", "fr"] {
                let unit = (localizations[language] as? [String: Any])?["stringUnit"] as? [String: Any]
                XCTAssertEqual(unit?["state"] as? String, "translated", "\(key) \(language)")
                values[language] = unit?["value"] as? String ?? ""
                XCTAssertFalse(values[language, default: ""].isEmpty, "\(key) \(language)")
            }
            XCTAssertNil(values["de"]?.rangeOfCharacter(from: notGerman), "\(key): de looks Spanish or French")
            XCTAssertNil(values["es"]?.rangeOfCharacter(from: notSpanish), "\(key): es looks German or French")
        }
    }
}
