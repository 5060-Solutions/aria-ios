import AriaKit
import XCTest
import Intents
@testable import AriaSoftphone

final class ManualSetupTests: XCTestCase {
    private func valid() -> ManualSetup {
        var form = ManualSetup()
        form.domain = "acme.ariaroute.com"
        form.extensionNumber = "1001"
        form.password = "s3cret"
        return form
    }

    func testAnEmptyFormNamesTheRequiredFields() {
        let problems = ManualSetup().problems()
        XCTAssertEqual(problems[.domain], .required)
        XCTAssertEqual(problems[.extensionNumber], .required)
        XCTAssertEqual(problems[.password], .required)
        XCTAssertNil(problems[.server])
        XCTAssertNil(problems[.apiUrl], "an empty API address means the default")
    }

    func testAValidFormUsesTheDefaultsForTheOptionalFields() throws {
        var form = valid()
        form.server = "sip.ariaroute.com"
        let credentials = try XCTUnwrap(form.credentials())
        XCTAssertEqual(credentials.apiUrl, ManualSetup.defaultApiUrl)
        XCTAssertEqual(credentials.server, "sip.ariaroute.com")
        XCTAssertEqual(credentials.tenantDomain, "acme.ariaroute.com")
        XCTAssertEqual(credentials.username, "1001")
        XCTAssertEqual(credentials.transport, "tls")
        XCTAssertEqual(credentials.port, 5061)
    }

    func testAnEmptyServerIsNeverTheTenantDomain() {
        // Aria tenant domains have no DNS records: registering to one fails
        // at the gateway ("no record found"), so the phone never rings.
        XCTAssertTrue(valid().isValid, "an empty server is not a form error")
        XCTAssertNil(valid().credentials(), "the server must come from the PBX first")
    }

    // MARK: - Asking the PBX for the server

    private final class ProvisionCalls {
        var calls: [(domain: String, username: String, password: String)] = []
    }

    func testAnEmptyServerIsAskedOfThePbxAndItsAnswerStored() async throws {
        var form = valid()
        form.domain = " Acme.AriaRoute.com "
        let record = ProvisionCalls()
        let credentials = try await form.resolveCredentials { domain, username, password in
            record.calls.append((domain, username, password))
            return PbxApiClient.ProvisionResponse(sipServer: "sip.ariaroute.com", sipDomain: "acme.ariaroute.com",
                                                  sipTransport: "udp")
        }
        XCTAssertEqual(record.calls.count, 1)
        XCTAssertEqual(record.calls.first?.domain, "acme.ariaroute.com")
        XCTAssertEqual(record.calls.first?.username, "1001")
        XCTAssertEqual(record.calls.first?.password, "s3cret")
        XCTAssertEqual(credentials.server, "sip.ariaroute.com")
        XCTAssertEqual(credentials.tenantDomain, "acme.ariaroute.com")
        // An SRV name carries no port: the TLS defaults stay.
        XCTAssertEqual(credentials.port, 5061)
        XCTAssertEqual(credentials.transport, "tls")
        XCTAssertEqual(credentials.apiUrl, ManualSetup.defaultApiUrl)
    }

    func testAPortFromThePbxComesWithItsTransport() async throws {
        let credentials = try await valid().resolveCredentials { _, _, _ in
            PbxApiClient.ProvisionResponse(sipServer: "PBX.Example.com", sipPort: 5080, sipTransport: "tcp")
        }
        XCTAssertEqual(credentials.server, "pbx.example.com")
        XCTAssertEqual(credentials.port, 5080)
        XCTAssertEqual(credentials.transport, "tcp")
    }

    func testATypedServerIsKeptAndThePbxIsNotAsked() async throws {
        var form = valid()
        form.server = "Custom.Example.com"
        let record = ProvisionCalls()
        let credentials = try await form.resolveCredentials { domain, username, password in
            record.calls.append((domain, username, password))
            return PbxApiClient.ProvisionResponse(sipServer: "sip.ariaroute.com")
        }
        XCTAssertTrue(record.calls.isEmpty)
        XCTAssertEqual(credentials.server, "custom.example.com")
    }

    func testAFailedLookupAsksForTheServerAndNeverFallsBackToTheDomain() async {
        for failure in [PbxApiClient.ApiError.httpError(statusCode: 503, message: ""),
                        PbxApiClient.ApiError.decodingError("Missing sip_server"),
                        URLError(.notConnectedToInternet)] as [Error] {
            do {
                let credentials = try await valid().resolveCredentials { _, _, _ in throw failure }
                XCTFail("stored \(credentials.server) after \(failure)")
            } catch let error as ManualSetup.LookupError {
                XCTAssertEqual(error, .serverUnknown)
                XCTAssertEqual(error.field, .server, "the form opens Advanced at the server field")
            } catch {
                XCTFail("unexpected error \(error)")
            }
        }
    }

    func testRejectedCredentialsSayWhatIsWrong() async {
        for status in [401, 403] {
            do {
                _ = try await valid().resolveCredentials { _, _, _ in
                    throw PbxApiClient.ApiError.httpError(statusCode: status, message: "")
                }
                XCTFail("signed in with rejected credentials")
            } catch let error as ManualSetup.LookupError {
                XCTAssertEqual(error, .rejected)
                XCTAssertEqual(error.field, .password)
            } catch {
                XCTFail("unexpected error \(error)")
            }
        }
        do {
            _ = try await valid().resolveCredentials { _, _, _ in
                throw PbxApiClient.ApiError.httpError(statusCode: 429, message: "")
            }
            XCTFail("signed in while rate limited")
        } catch let error as ManualSetup.LookupError {
            XCTAssertEqual(error, .tooManyAttempts)
        } catch {
            XCTFail("unexpected error \(error)")
        }
    }

    func testAnUnusableServerFromThePbxIsRefused() async {
        do {
            let credentials = try await valid().resolveCredentials { _, _, _ in
                PbxApiClient.ProvisionResponse(sipServer: "sip:bad host")
            }
            XCTFail("stored \(credentials.server)")
        } catch let error as ManualSetup.LookupError {
            XCTAssertEqual(error, .serverUnknown)
        } catch {
            XCTFail("unexpected error \(error)")
        }
    }

    func testTheApiMustBeHttps() {
        var form = valid()
        form.apiUrl = "http://api.acme.example"
        XCTAssertEqual(form.problems()[.apiUrl], .notHttps)
        form.apiUrl = "https://user:pw@api.acme.example"
        XCTAssertEqual(form.problems()[.apiUrl], .invalidUrl)
        form.apiUrl = "api.acme.example"
        XCTAssertNotNil(form.problems()[.apiUrl])
        form.apiUrl = " https://api.acme.example "
        XCTAssertNil(form.problems()[.apiUrl])
        form.server = "sip.acme.example"
        XCTAssertEqual(form.credentials()?.apiUrl, "https://api.acme.example")
    }

    func testHostsAndExtensionsAreChecked() {
        var form = valid()
        form.domain = "acme example"
        XCTAssertEqual(form.problems()[.domain], .invalidHost)
        form = valid()
        form.server = "sip:pbx.example.com"
        XCTAssertEqual(form.problems()[.server], .invalidHost)
        form.server = "10.0.0.5"
        XCTAssertNil(form.problems()[.server])
        form = valid()
        form.extensionNumber = "10 01"
        XCTAssertEqual(form.problems()[.extensionNumber], .invalidExtension)
        XCTAssertNil(form.credentials())
    }
}

final class DeepLinkTests: XCTestCase {
    private func parse(_ string: String) -> DeepLink? {
        DeepLink.parse(URL(string: string)!)
    }

    func testAVersionedSetupLinkIsKeptWhole() {
        let link = "aria://provision?v=1&url=https%3A%2F%2Fapi.example.com%2Fprovision%2Fsoftphone%2Fabc"
        XCTAssertEqual(parse(link), .setupLink(link))
    }

    func testALegacyLinkIsParsedAsBefore() {
        let pass = Data("pw".utf8).base64EncodedString()
        guard case .legacyProvisioning(let credentials)? =
                parse("aria://provision?server=sip.example.com&user=1001&pass=\(pass)&api=https://api.example.com&tenant=acme.example.com") else {
            return XCTFail("expected a legacy link")
        }
        XCTAssertEqual(credentials.username, "1001")
        XCTAssertEqual(credentials.password, "pw")
        XCTAssertNil(parse("aria://provision?server=x"), "incomplete legacy link")
    }

    func testSipTelAndCallLinksDial() {
        XCTAssertEqual(parse("sip:1001@pbx.example.com;transport=tls"), .dial("1001@pbx.example.com"))
        XCTAssertEqual(parse("sips:2002@pbx.example.com"), .dial("2002@pbx.example.com"))
        XCTAssertEqual(parse("tel:+15551234567"), .dial("+15551234567"))
        XCTAssertEqual(parse("aria://call?to=1003"), .dial("1003"))
        XCTAssertNil(parse("aria://call"))
        XCTAssertNil(parse("aria://elsewhere"))
        XCTAssertNil(parse("https://example.com"))
    }

    func testARecentsCallBackDialsTheHandle() {
        let person = INPerson(personHandle: INPersonHandle(value: "1001", type: .phoneNumber),
                              nameComponents: nil, displayName: nil, image: nil,
                              contactIdentifier: nil, customIdentifier: nil)
        let intent = INStartCallIntent(callRecordFilter: nil, callRecordToCallBack: nil, audioRoute: .unknown,
                                       destinationType: .normal, contacts: [person], callCapability: .audioCall)
        XCTAssertEqual(DeepLink.parse(intent), .dial("1001"))
    }

    @MainActor
    func testADialLinkWithoutAnAccountOnlyHandsOffEmergencyNumbers() {
        let coordinator = DeepLinkCoordinator()
        coordinator.isSignedIn = { false }
        var opened: [URL] = []
        let saved = EmergencyDialer.open
        EmergencyDialer.open = { opened.append($0) }
        defer { EmergencyDialer.open = saved }

        coordinator.handle(URL(string: "tel:1001")!)
        XCTAssertNil(coordinator.pending)
        coordinator.handle(URL(string: "tel:911")!)
        XCTAssertNil(coordinator.pending)
        XCTAssertEqual(opened.map(\.absoluteString), ["tel:911"])
    }

    @MainActor
    func testADialLinkWhileSignedInWaitsForConfirmation() {
        let coordinator = DeepLinkCoordinator()
        coordinator.isSignedIn = { true }
        coordinator.handle(URL(string: "sip:1001@pbx.example.com")!)
        XCTAssertEqual(coordinator.pending?.link, .dial("1001@pbx.example.com"))
        coordinator.dismiss()
        XCTAssertNil(coordinator.pending)
    }
}

final class SetupLinkTests: XCTestCase {
    func testHostedLinkKeepsIssuerAndUsesAccountApiForSignIn() {
        let account = ProvisionedAccount(
            username: "101", authUsername: nil, password: "pw", domain: "acme.ariaroute.com",
            transport: "tls", port: 5061, outboundProxy: "edge.ariaroute.com:5061", voicemail: "*97",
            srtp: nil, tenantName: "Acme", displayName: "Sam", serverHost: "provision.ariaroute.com"
        )
        let credentials = ProvisioningCredentials(redeemed: account)
        XCTAssertEqual(account.serverHost, "provision.ariaroute.com")
        XCTAssertEqual(credentials.apiUrl, "https://api.ariaroute.com")
        XCTAssertEqual(credentials.server, "edge.ariaroute.com")
        XCTAssertEqual(credentials.tenantDomain, "acme.ariaroute.com")
        for host in ["provision.ariaroute.com:8443", "provision.ariaroute.com.example.org", "api.example.org"] {
            XCTAssertEqual(SetupLinkService.accountApi(for: host), "https://\(host)")
        }
    }

    func testRepairOnlyUpdatesAnExistingHostedSetupAddress() throws {
        let suite = "SetupLinkTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = AccountSettings.Key.apiUrl
        let old = "https://provision.ariaroute.com"
        defaults.set(old, forKey: key)
        SetupLinkService.repairHostedApi(in: defaults)
        XCTAssertEqual(defaults.string(forKey: key), old)
        defaults.set("101", forKey: AccountSettings.Key.username)
        defaults.set("acme.ariaroute.com.example.org", forKey: AccountSettings.Key.domain)
        SetupLinkService.repairHostedApi(in: defaults)
        XCTAssertEqual(defaults.string(forKey: key), old)
        defaults.set("acme.ariaroute.com", forKey: AccountSettings.Key.domain)
        defaults.set("edge.ariaroute.com", forKey: AccountSettings.Key.registrar)
        for origin in [old + ":8443", old + ".example.org", old + "/custom", "https://api.example.org"] {
            defaults.set(origin, forKey: key)
            SetupLinkService.repairHostedApi(in: defaults)
            XCTAssertEqual(defaults.string(forKey: key), origin)
        }
        defaults.set(old, forKey: key)
        SetupLinkService.repairHostedApi(in: defaults)
        SetupLinkService.repairHostedApi(in: defaults)
        XCTAssertEqual(defaults.string(forKey: key), "https://api.ariaroute.com")
        XCTAssertEqual(defaults.string(forKey: AccountSettings.Key.registrar), "edge.ariaroute.com")
        XCTAssertEqual(defaults.string(forKey: AccountSettings.Key.username), "101")
    }

    func testVersionedLinksAreToldApartFromLegacyOnes() {
        XCTAssertTrue(SetupLinkService.isVersionedLink("aria://provision?v=1&url=x"))
        XCTAssertTrue(SetupLinkService.isVersionedLink("ARIA://Provision?v=1&url=x"))
        XCTAssertFalse(SetupLinkService.isVersionedLink("aria://provision?server=x&user=y"))
        XCTAssertFalse(SetupLinkService.isVersionedLink("https://example.com?v=1"))
    }

    func testTheCoreRefusesAPlainHttpLinkBeforeAnyRequest() {
        let link = "aria://provision?v=1&url=http%3A%2F%2Fapi.example.com%2Fprovision%2Fsoftphone%2Fabc"
        XCTAssertThrowsError(try provisionPreview(link: link)) { error in
            guard case ProvisionError.InvalidLink? = error as? ProvisionError else {
                return XCTFail("expected InvalidLink, got \(error)")
            }
        }
    }

    func testARedeemedAccountSignsInAgainstTheSetupServer() {
        let account = ProvisionedAccount(
            username: "1001", authUsername: nil, password: "pw", domain: "acme.example.com",
            transport: "auto", port: 0, outboundProxy: "edge.example.com:5070", voicemail: "*97",
            srtp: nil, tenantName: "Acme", displayName: "Ann", serverHost: "api.example.com:8443"
        )
        let credentials = ProvisioningCredentials(redeemed: account)
        XCTAssertEqual(credentials.apiUrl, "https://api.example.com:8443")
        XCTAssertEqual(credentials.server, "edge.example.com")
        XCTAssertEqual(credentials.tenantDomain, "acme.example.com")
        XCTAssertEqual(credentials.transport, "tls", "auto falls back to TLS")
        XCTAssertEqual(credentials.port, 5061)
        XCTAssertEqual(credentials.voicemail, "*97")
        XCTAssertTrue(isValidProvisioningDestination(apiUrl: credentials.apiUrl, server: credentials.server))
    }

    func testWithoutAProxyTheDomainIsTheServer() {
        let account = ProvisionedAccount(
            username: "1001", authUsername: nil, password: "pw", domain: "acme.example.com",
            transport: "udp", port: 5080, outboundProxy: nil, voicemail: nil,
            srtp: nil, tenantName: "Acme", displayName: "1001", serverHost: "api.example.com"
        )
        let credentials = ProvisioningCredentials(redeemed: account)
        XCTAssertEqual(credentials.server, "acme.example.com")
        XCTAssertEqual(credentials.port, 5080)
        XCTAssertEqual(credentials.transport, "udp")
    }

    func testThePreviewAndRedeemRunOffTheMainThread() async throws {
        let preview = ProvisionPreview(tenantName: "Acme", extension: "1001", displayName: "Ann",
                                       domain: "acme.example.com", expiresAt: nil, serverHost: "api.example.com")
        var previewOnMain: Bool?
        let service = SetupLinkService(
            preview: { _ in previewOnMain = Thread.isMainThread; return preview },
            redeem: { _ in throw ProvisionError.Expired(message: "gone") }
        )
        let fetched = try await service.fetchPreview("aria://provision?v=1&url=x")
        XCTAssertEqual(fetched.serverHost, "api.example.com")
        XCTAssertEqual(previewOnMain, false)
        do {
            _ = try await service.fetchAccount("aria://provision?v=1&url=x")
            XCTFail("expected Expired")
        } catch {
            XCTAssertTrue(SetupLinkService.describe(error).contains("expired"))
        }
    }
}
