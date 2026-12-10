import AriaKit
import XCTest
@testable import AriaSoftphone

/// iPhones set up by "Enter Manually" with the SIP server left empty stored
/// the tenant domain as the registrar. Tenant domains have no DNS records, so
/// the gateway could never register them and they never rang. The repair
/// asks the PBX for the server once and registers again.
@MainActor
final class SipServerRepairTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite = ""
    private var provisionCalls: [(apiUrl: String, domain: String, username: String, password: String)] = []
    private var answer: Result<PbxApiClient.ProvisionResponse, Error> = .success(
        PbxApiClient.ProvisionResponse(sipServer: "sip.ariaroute.com", sipDomain: "test.ariaroute.com",
                                       sipTransport: "udp"))
    private var reregistrations = 0
    private var reregisterError: Error?
    private var accountUpdates = 0
    private var password: String? = "s3cret"
    /// Runs inside the provision call, to change the account mid-flight.
    private var duringProvision: (() -> Void)?

    private struct Offline: Error {}

    override func setUp() async throws {
        suite = "SipServerRepairTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        provisionCalls = []
        answer = .success(PbxApiClient.ProvisionResponse(sipServer: "sip.ariaroute.com",
                                                         sipDomain: "test.ariaroute.com", sipTransport: "udp"))
        reregistrations = 0
        reregisterError = nil
        accountUpdates = 0
        password = "s3cret"
        duringProvision = nil
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
    }

    private func store(registrar: String, domain: String = "test.ariaroute.com", port: Int = 5061,
                       transport: String = "tls") {
        AccountSettings(
            username: "1001", domain: domain, registrar: registrar, port: port, transport: transport,
            displayName: "1001", apiUrl: "https://api.ariaroute.com", gatewayUrl: "https://push.ariaroute.com",
            voicemailNumber: ""
        ).save(to: defaults)
    }

    private func repair() -> SipServerRepair {
        SipServerRepair(
            defaults: defaults,
            password: { [unowned self] in password },
            provision: { [unowned self] apiUrl, domain, username, password in
                provisionCalls.append((apiUrl, domain, username, password))
                duringProvision?()
                return try answer.get()
            },
            reregister: { [unowned self] in
                reregistrations += 1
                if let reregisterError { throw reregisterError }
            },
            accountUpdated: { [unowned self] in accountUpdates += 1 }
        )
    }

    func testARegistrarEqualToTheDomainIsRepairedAndRegisteredAgainOnce() async {
        store(registrar: "test.ariaroute.com")

        let outcome = await repair().run()

        XCTAssertEqual(outcome, .repaired("sip.ariaroute.com"))
        XCTAssertEqual(provisionCalls.count, 1)
        XCTAssertEqual(provisionCalls.first?.apiUrl, "https://api.ariaroute.com")
        XCTAssertEqual(provisionCalls.first?.domain, "test.ariaroute.com")
        XCTAssertEqual(provisionCalls.first?.username, "1001")
        XCTAssertEqual(provisionCalls.first?.password, "s3cret")
        let account = AccountSettings.load(from: defaults)
        XCTAssertEqual(account.registrar, "sip.ariaroute.com")
        XCTAssertEqual(account.domain, "test.ariaroute.com", "the SIP domain stays the tenant's")
        XCTAssertEqual(account.port, 5061, "an SRV name carries no port: the stored one stays")
        XCTAssertEqual(account.transport, "tls")
        XCTAssertEqual(reregistrations, 1, "the gateway must learn the new sip_registrar")
        XCTAssertEqual(accountUpdates, 1, "a paired watch gets the new server too")

        // Idempotent: the next launch does nothing.
        let again = await repair().run()
        XCTAssertEqual(again, .notNeeded)
        XCTAssertEqual(provisionCalls.count, 1)
        XCTAssertEqual(reregistrations, 1)
        XCTAssertEqual(accountUpdates, 1)
    }

    func testTheDomainIsComparedWithoutCase() async {
        store(registrar: "Test.AriaRoute.com")
        let outcome = await repair().run()
        XCTAssertEqual(outcome, .repaired("sip.ariaroute.com"))
    }

    func testAnEmptyRegistrarIsRepaired() async {
        store(registrar: "")
        let outcome = await repair().run()
        XCTAssertEqual(outcome, .repaired("sip.ariaroute.com"))
        XCTAssertEqual(AccountSettings.load(from: defaults).registrar, "sip.ariaroute.com")
        XCTAssertEqual(reregistrations, 1)
    }

    func testACustomRegistrarIsNeverTouched() async {
        store(registrar: "pbx.custom.example")
        let outcome = await repair().run()
        XCTAssertEqual(outcome, .notNeeded)
        XCTAssertTrue(provisionCalls.isEmpty)
        XCTAssertEqual(AccountSettings.load(from: defaults).registrar, "pbx.custom.example")
        XCTAssertEqual(reregistrations, 0)
        XCTAssertEqual(accountUpdates, 0)
    }

    func testAFailureChangesNothingAndIsRetriedNextLaunch() async {
        store(registrar: "test.ariaroute.com")
        answer = .failure(Offline())

        let outcome = await repair().run()

        XCTAssertEqual(outcome, .failed)
        XCTAssertEqual(AccountSettings.load(from: defaults).registrar, "test.ariaroute.com")
        XCTAssertEqual(reregistrations, 0)
        XCTAssertEqual(accountUpdates, 0)

        answer = .success(PbxApiClient.ProvisionResponse(sipServer: "sip.ariaroute.com"))
        let retried = await repair().run()
        XCTAssertEqual(retried, .repaired("sip.ariaroute.com"))
        XCTAssertEqual(provisionCalls.count, 2)
    }

    func testARejectedPasswordChangesNothing() async {
        store(registrar: "test.ariaroute.com")
        answer = .failure(PbxApiClient.ApiError.httpError(statusCode: 401, message: ""))
        let outcome = await repair().run()
        XCTAssertEqual(outcome, .failed)
        XCTAssertEqual(AccountSettings.load(from: defaults).registrar, "test.ariaroute.com")
        XCTAssertEqual(reregistrations, 0)
    }

    func testWithoutAPasswordThePbxIsNotAsked() async {
        store(registrar: "test.ariaroute.com")
        password = nil
        let outcome = await repair().run()
        XCTAssertEqual(outcome, .deferred)
        XCTAssertTrue(provisionCalls.isEmpty)
    }

    func testAnUnusableServerFromThePbxIsNotStored() async {
        store(registrar: "test.ariaroute.com")
        answer = .success(PbxApiClient.ProvisionResponse(sipServer: "sip:bad host"))
        let outcome = await repair().run()
        XCTAssertEqual(outcome, .failed)
        XCTAssertEqual(AccountSettings.load(from: defaults).registrar, "test.ariaroute.com")
        XCTAssertEqual(reregistrations, 0)
    }

    func testAPortFromThePbxIsStoredWithItsTransport() async {
        store(registrar: "test.ariaroute.com")
        answer = .success(PbxApiClient.ProvisionResponse(sipServer: "pbx.example.com", sipPort: 5080,
                                                         sipTransport: "tcp"))
        _ = await repair().run()
        let account = AccountSettings.load(from: defaults)
        XCTAssertEqual(account.registrar, "pbx.example.com")
        XCTAssertEqual(account.port, 5080)
        XCTAssertEqual(account.transport, "tcp")
    }

    func testAnAnswerThatIsTheDomainIsRememberedAndNotAskedAgain() async {
        // A PBX whose domain really is its SIP server: nothing to change, and
        // no reason to spend a SIP-password attempt on every launch.
        store(registrar: "test.ariaroute.com")
        answer = .success(PbxApiClient.ProvisionResponse(sipServer: "test.ariaroute.com"))
        let outcome = await repair().run()
        XCTAssertEqual(outcome, .notNeeded)
        XCTAssertEqual(reregistrations, 0)
        _ = await repair().run()
        XCTAssertEqual(provisionCalls.count, 1)
    }

    func testAnAccountChangedMeanwhileIsLeftAlone() async {
        store(registrar: "test.ariaroute.com")
        duringProvision = { [unowned self] in
            // The user signed in with a QR code while the call was out.
            store(registrar: "pbx.custom.example", domain: "other.ariaroute.com")
        }
        let outcome = await repair().run()
        XCTAssertEqual(outcome, .notNeeded)
        let account = AccountSettings.load(from: defaults)
        XCTAssertEqual(account.registrar, "pbx.custom.example")
        XCTAssertEqual(account.domain, "other.ariaroute.com")
        XCTAssertEqual(reregistrations, 0)
    }

    func testAFailedRegistrationKeepsTheRepairedServer() async {
        store(registrar: "test.ariaroute.com")
        reregisterError = Offline()
        let outcome = await repair().run()
        XCTAssertEqual(outcome, .repaired("sip.ariaroute.com"))
        // The launch-time restore registers with the stored server next time.
        XCTAssertEqual(AccountSettings.load(from: defaults).registrar, "sip.ariaroute.com")
        XCTAssertEqual(reregistrations, 1)
    }

    func testNotSignedInDoesNothing() async {
        let outcome = await repair().run()
        XCTAssertEqual(outcome, .notNeeded)
        XCTAssertTrue(provisionCalls.isEmpty)
    }

    func testSignOutForgetsTheCheck() async {
        store(registrar: "test.ariaroute.com")
        answer = .success(PbxApiClient.ProvisionResponse(sipServer: "test.ariaroute.com"))
        _ = await repair().run()
        AccountSettings.clear(from: defaults)
        XCTAssertNil(defaults.object(forKey: SipServerRepair.checkedKey))
    }
}
