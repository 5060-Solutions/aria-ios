@testable import AriaKit
import Foundation
@testable import AriaWatch

/// A store over a throwaway UserDefaults suite, wiped of Keychain items too.
func makeTestStore() -> (WatchAccountStore, UserDefaults) {
    let suite = "watch-tests-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    let store = WatchAccountStore(
        defaults: defaults, glance: GlanceStore(defaults: UserDefaults(suiteName: suite + ".glance")!, reload: {}))
    store.wipe()
    return (store, defaults)
}

func testPayload(generation: Int64 = 20, extensionNumber: String = "101",
                 password: String = "s3cret-pass") -> WatchAccountPayload {
    WatchAccountPayload(
        generation: generation, apiUrl: "https://pbx.example.com", tenantDomain: "acme.example.com",
        extensionNumber: extensionNumber, sipPassword: password, sipDomain: "sip.example.com",
        sipRegistrar: nil, sipTransport: "tls", sipPort: 5061, displayName: "Pat Doe",
        voicemailNumber: "*97")
}

func stubClient(_ baseUrl: String) -> PbxApiClient {
    PbxApiClient(baseUrl: baseUrl, transport: StubURLProtocol.transport)
}

let loginJSON = #"{"token":"jwt-new","extension_id":"e1","tenant_id":"t1"}"#

extension StubURLProtocol.Recorded {
    var path: String { url.path }
}
