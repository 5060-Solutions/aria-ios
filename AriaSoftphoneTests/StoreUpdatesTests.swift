import XCTest
@testable import AriaSoftphone

final class VersionNumberTests: XCTestCase {
    func testComparesNumericallyNotAsText() {
        XCTAssertLessThan(VersionNumber("1.1.9")!, VersionNumber("1.1.10")!)
        XCTAssertLessThan(VersionNumber("1.9")!, VersionNumber("1.10")!)
        XCTAssertLessThan(VersionNumber("1.1.2")!, VersionNumber("2.0")!)
    }

    func testMissingComponentsAreZero() {
        XCTAssertEqual(VersionNumber("1.1"), VersionNumber("1.1.0"))
        XCTAssertEqual(VersionNumber("2"), VersionNumber("2.0.0"))
        XCTAssertLessThan(VersionNumber("1.1")!, VersionNumber("1.1.1")!)
    }

    func testBuildNumbersAndFourParts() {
        XCTAssertLessThan(VersionNumber("2612051610")!, VersionNumber("2612091200")!)
        XCTAssertLessThan(VersionNumber("1.1.2.3")!, VersionNumber("1.1.2.10")!)
    }

    func testRejectsAnythingElse() {
        for bad in ["", "1..2", "1.2.", "v1.2", "1.2-beta", "1.2.3.4.5", "١.٢"] {
            XCTAssertNil(VersionNumber(bad), bad)
        }
    }
}

final class UpdatePolicyTests: XCTestCase {
    private let day = UpdatePolicy.checkInterval

    func testChecksAtMostOnceADay() {
        let last = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertTrue(UpdatePolicy.isDue(lastCheck: nil, now: last))
        XCTAssertFalse(UpdatePolicy.isDue(lastCheck: last, now: last.addingTimeInterval(day - 1)))
        XCTAssertTrue(UpdatePolicy.isDue(lastCheck: last, now: last.addingTimeInterval(day)))
        // A clock set back does not stop checks.
        XCTAssertTrue(UpdatePolicy.isDue(lastCheck: last.addingTimeInterval(10 * day), now: last))
    }

    func testRequiredOnlyBelowAKnownMinimum() {
        XCTAssertFalse(UpdatePolicy.isRequired(installed: "1.0.0", state: UpdateState()))
        XCTAssertTrue(UpdatePolicy.isRequired(installed: "1.0.9", state: UpdateState(minimum: "1.1.0")))
        XCTAssertFalse(UpdatePolicy.isRequired(installed: "1.1", state: UpdateState(minimum: "1.1.0")))
        XCTAssertFalse(UpdatePolicy.isRequired(installed: "1.1.2", state: UpdateState(minimum: "1.1.0")))
        // Unparseable on either side: never.
        XCTAssertFalse(UpdatePolicy.isRequired(installed: "", state: UpdateState(minimum: "1.1.0")))
        XCTAssertFalse(UpdatePolicy.isRequired(installed: "1.0", state: UpdateState(minimum: "soon")))
    }

    func testTheRequiredScreenNeverShowsDuringACall() {
        let old = UpdateState(minimum: "1.1.0")
        XCTAssertTrue(UpdatePolicy.showRequiredScreen(installed: "1.0.0", state: old, callActive: false))
        XCTAssertFalse(UpdatePolicy.showRequiredScreen(installed: "1.0.0", state: old, callActive: true))
    }

    func testTheBannerShowsForANewerUndismissedVersion() {
        XCTAssertTrue(UpdatePolicy.showBanner(installed: "1.1.1", state: UpdateState(storeVersion: "1.1.2")))
        XCTAssertFalse(UpdatePolicy.showBanner(installed: "1.1.2", state: UpdateState(storeVersion: "1.1.2")))
        // A TestFlight or development build ahead of the store.
        XCTAssertFalse(UpdatePolicy.showBanner(installed: "1.2.0", state: UpdateState(storeVersion: "1.1.2")))
        XCTAssertFalse(UpdatePolicy.showBanner(installed: "1.1.1", state: UpdateState()))
    }

    func testADismissalLastsUntilANewerVersion() {
        XCTAssertFalse(UpdatePolicy.showBanner(installed: "1.1.1", state: UpdateState(storeVersion: "1.1.2", dismissedVersion: "1.1.2")))
        XCTAssertTrue(UpdatePolicy.showBanner(installed: "1.1.1", state: UpdateState(storeVersion: "1.1.3", dismissedVersion: "1.1.2")))
    }

    func testRequiredOnlyWhenTheStoreCanGiveThisDeviceAVersionThatMeetsIt() {
        let base = UpdateState(minimum: "1.1.0")
        // Store unknown (lookup failed): the minimum decides.
        XCTAssertTrue(UpdatePolicy.isRequired(installed: "1.0.0", state: base))
        var state = base
        state.storeVersion = "1.1.2"
        state.storeInstallable = true
        XCTAssertTrue(UpdatePolicy.isRequired(installed: "1.0.0", state: state))
        // This iOS cannot install it: nothing to update to.
        state.storeInstallable = false
        XCTAssertFalse(UpdatePolicy.isRequired(installed: "1.0.0", state: state))
        // A stale lookup still below the minimum.
        state.storeInstallable = true
        state.storeVersion = "1.0.5"
        XCTAssertFalse(UpdatePolicy.isRequired(installed: "1.0.0", state: state))
    }

    func testNoBannerForAReleaseThisDeviceCannotInstall() {
        var state = UpdateState(storeVersion: "1.1.2")
        state.storeInstallable = false
        XCTAssertFalse(UpdatePolicy.showBanner(installed: "1.1.1", state: state))
    }

    func testNoBannerWhileRequired() {
        XCTAssertFalse(UpdatePolicy.showBanner(installed: "1.0.0", state: UpdateState(minimum: "1.1.0", storeVersion: "1.1.2")))
    }

    func testAStoreReleaseForANewerIOSIsNotOffered() {
        let release = StoreRelease(version: "2.0", minimumOSVersion: "27.0")
        XCTAssertFalse(UpdatePolicy.canInstall(release, osVersion: "26.2"))
        XCTAssertTrue(UpdatePolicy.canInstall(release, osVersion: "27.0"))
        XCTAssertTrue(UpdatePolicy.canInstall(StoreRelease(version: "2.0", minimumOSVersion: nil), osVersion: "26.0"))
    }

    func testTheMessageFollowsTheLanguageWithEnglishAsFallback() {
        let message = ["en": "Update.", "de": "Aktualisieren."]
        XCTAssertEqual(UpdatePolicy.localizedMessage(message, language: "de"), "Aktualisieren.")
        XCTAssertEqual(UpdatePolicy.localizedMessage(message, language: "de-AT"), "Aktualisieren.")
        XCTAssertEqual(UpdatePolicy.localizedMessage(message, language: "es"), "Update.")
        XCTAssertNil(UpdatePolicy.localizedMessage([:], language: "es"))
    }

    func testParsesThePublishedFile() throws {
        let json = #"{"ios":{"minimum":"1.1.0","latest":"1.1.2"},"android":{"minimumVersionCode":7,"latest":"1.1.1"}}"#
        XCTAssertEqual(UpdateConfig.parse(Data(json.utf8)), UpdateConfig(minimum: "1.1.0", latest: "1.1.2", message: nil))
        XCTAssertNil(UpdateConfig.parse(Data("nope".utf8)))
        XCTAssertNil(UpdateConfig.parse(Data(#"{"android":{"minimumVersionCode":7}}"#.utf8)))
        XCTAssertNil(UpdateConfig.parse(Data(#"{"ios":{"minimum":"soon"}}"#.utf8)))
    }

    func testParsesTheLookupAnswer() {
        let json = #"{"resultCount":1,"results":[{"version":"1.1.2","minimumOsVersion":"26.0","trackName":"Aria"}]}"#
        XCTAssertEqual(StoreRelease.parse(Data(json.utf8)), StoreRelease(version: "1.1.2", minimumOSVersion: "26.0"))
        XCTAssertNil(StoreRelease.parse(Data(#"{"resultCount":0,"results":[]}"#.utf8)))
    }

    func testFixtureArguments() {
        XCTAssertEqual(FixtureMode.updateState(arguments: []), UpdateState())
        XCTAssertEqual(FixtureMode.updateState(arguments: ["-FixtureUpdateAvailable"]).storeVersion, "99.0")
        XCTAssertEqual(FixtureMode.updateState(arguments: ["-FixtureUpdateRequired"]).minimum, "99.0")
    }

    func testEmergencyNumbersOfferedOnTheRequiredScreenAreAllHandedOff() {
        for region in ["US", "GB", "AU", "DE", nil] {
            let numbers = EmergencyDialer.localNumbers(region: region)
            XCTAssertFalse(numbers.isEmpty)
            for number in numbers { XCTAssertTrue(EmergencyDialer.isEmergency(number), number) }
        }
        XCTAssertEqual(EmergencyDialer.localNumbers(region: "US"), ["911"])
    }
}

private final class FakeFetcher: StoreUpdateFetching, @unchecked Sendable {
    var config: UpdateConfig?
    var release: StoreRelease?
    var configFetches = 0
    var releaseFetches = 0

    init(config: UpdateConfig? = nil, release: StoreRelease? = nil) {
        self.config = config
        self.release = release
    }

    func fetchConfig() async -> UpdateConfig? {
        configFetches += 1
        return config
    }

    func fetchStoreRelease() async -> StoreRelease? {
        releaseFetches += 1
        return release
    }
}

@MainActor
final class StoreUpdatesTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite: String!
    private var now = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() {
        super.setUp()
        suite = "StoreUpdatesTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private func make(_ fetcher: FakeFetcher, installed: String = "1.1.1", os: String = "26.2") -> StoreUpdates {
        StoreUpdates(fetcher: fetcher, defaults: defaults, now: { [unowned self] in now },
                     installedVersion: installed, osVersion: os)
    }

    func testACheckReadsTheMinimumAndTheStore() async {
        let updates = make(FakeFetcher(config: UpdateConfig(minimum: "1.1.0"), release: StoreRelease(version: "1.1.2")))
        await updates.becameActive()
        XCTAssertEqual(updates.state, UpdateState(minimum: "1.1.0", storeVersion: "1.1.2", storeInstallable: true))
        XCTAssertTrue(updates.showsBanner)
        XCTAssertFalse(updates.showsRequired(callActive: false))
    }

    func testOncePerDay() async {
        let fetcher = FakeFetcher(config: UpdateConfig(minimum: "1.1.0"), release: StoreRelease(version: "1.1.2"))
        let updates = make(fetcher)
        await updates.becameActive()
        now = now.addingTimeInterval(UpdatePolicy.checkInterval - 1)
        await updates.becameActive()
        XCTAssertEqual(fetcher.configFetches, 1)
        XCTAssertEqual(fetcher.releaseFetches, 1)
        now = now.addingTimeInterval(1)
        await updates.becameActive()
        XCTAssertEqual(fetcher.configFetches, 2)
    }

    func testANetworkFailureWithNothingKnownPromptsNothingAndRetries() async {
        let fetcher = FakeFetcher()
        let updates = make(fetcher, installed: "1.0.0")
        await updates.becameActive()
        XCTAssertFalse(updates.showsBanner)
        XCTAssertFalse(updates.showsRequired(callActive: false))
        // Not counted as today's check.
        fetcher.config = UpdateConfig(minimum: "1.1.0")
        await updates.becameActive()
        XCTAssertTrue(updates.showsRequired(callActive: false))
        XCTAssertFalse(updates.showsRequired(callActive: true))
    }

    func testANetworkFailureKeepsTheLastMinimum() async {
        let fetcher = FakeFetcher(config: UpdateConfig(minimum: "1.1.0"))
        await make(fetcher, installed: "1.0.0").becameActive()
        fetcher.config = nil
        now = now.addingTimeInterval(UpdatePolicy.checkInterval)
        let restarted = make(fetcher, installed: "1.0.0")
        await restarted.becameActive()
        XCTAssertTrue(restarted.showsRequired(callActive: false))
    }

    func testADismissalIsRememberedPerVersion() async {
        let fetcher = FakeFetcher(config: UpdateConfig(minimum: "1.1.0"), release: StoreRelease(version: "1.1.2"))
        let updates = make(fetcher)
        await updates.becameActive()
        updates.dismissBanner()
        XCTAssertFalse(updates.showsBanner)
        // Across a restart.
        XCTAssertFalse(make(fetcher).showsBanner)
        // A newer release the next day shows again.
        fetcher.release = StoreRelease(version: "1.1.3")
        now = now.addingTimeInterval(UpdatePolicy.checkInterval)
        await updates.becameActive()
        XCTAssertTrue(updates.showsBanner)
    }

    func testWhileBlockedEveryActivationChecksSoALoweredMinimumUnblocksAtOnce() async {
        let fetcher = FakeFetcher(config: UpdateConfig(minimum: "1.2.0"))
        let updates = make(fetcher, installed: "1.1.0")
        await updates.becameActive()
        XCTAssertTrue(updates.showsRequired(callActive: false))
        fetcher.config = UpdateConfig(minimum: "1.0.0")
        now = now.addingTimeInterval(60)
        await updates.becameActive()
        XCTAssertEqual(fetcher.configFetches, 2)
        XCTAssertFalse(updates.showsRequired(callActive: false))
    }

    func testAFailedLookupKeepsTheLastStoreVersion() async {
        let fetcher = FakeFetcher(config: UpdateConfig(minimum: "1.1.0"), release: StoreRelease(version: "1.1.2"))
        let updates = make(fetcher)
        await updates.becameActive()
        fetcher.release = nil
        now = now.addingTimeInterval(UpdatePolicy.checkInterval)
        await updates.becameActive()
        XCTAssertTrue(updates.showsBanner)
    }

    func testAReleaseThisDeviceCannotInstallIsNotOffered() async {
        let updates = make(FakeFetcher(config: UpdateConfig(minimum: "1.1.0"), release: StoreRelease(version: "2.0", minimumOSVersion: "27.0")))
        await updates.becameActive()
        XCTAssertFalse(updates.showsBanner)
    }

    func testUpdateOpensTheAppStorePage() {
        let updates = make(FakeFetcher())
        var opened: URL?
        updates.openURL = { opened = $0 }
        updates.openAppStore()
        XCTAssertEqual(opened?.absoluteString, "itms-apps://apps.apple.com/app/id6840804628")
    }
}
