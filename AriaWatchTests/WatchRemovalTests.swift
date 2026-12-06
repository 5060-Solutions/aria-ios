@testable import AriaKit
import XCTest
@testable import AriaWatch

/// Removing the watch's own PBX device: the outcome mapping, the small
/// pending entry, and the retry when the app next runs.
final class WatchRemovalTests: XCTestCase {
    private var store: WatchAccountStore!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        StubURLProtocol.reset()
        (store, defaults) = makeTestStore()
        store.save(testPayload())
        store.jwt = "jwt-old"
        store.pbxDeviceId = "d1"
        store.heldGeneration = 20
    }

    override func tearDown() {
        store.wipe()
        StubURLProtocol.reset()
        super.tearDown()
    }

    private var account: AccountIdentity { testPayload().identity }

    private func respondToRegisterThenUnregister(_ status: Int) {
        let store = store!
        StubURLProtocol.handler = { request in
            switch request.url!.path {
            case "/api/v1/auth/extension-login": return (200, Data(loginJSON.utf8))
            case "/api/v1/devices/register":
                store.wipe()
                return (200, Data(#"{"device_id":"d9"}"#.utf8))
            default: return (status, Data())
            }
        }
    }

    // MARK: - The late registration is taken away again

    func testLateRegistrationRemovedWithA404KeepsNothing() async {
        store.pbxDeviceId = nil
        respondToRegisterThenUnregister(404)
        let result = await WatchSignIn(store: store, client: stubClient).signIn()
        XCTAssertEqual(result, .needsPairing)
        XCTAssertTrue(store.pendingRemovals.entries.isEmpty)
    }

    func testLateRegistrationThatCannotBeRemovedIsKeptForARetry() async {
        store.pbxDeviceId = nil
        respondToRegisterThenUnregister(502)
        let result = await WatchSignIn(store: store, client: stubClient).signIn()
        XCTAssertEqual(result, .needsPairing)
        XCTAssertEqual(store.pendingRemovals.entries, [PendingDeviceRemoval(deviceId: "d9", account: account)])
    }

    func testTheKeptEntryHoldsNoSecret() async throws {
        store.pbxDeviceId = nil
        respondToRegisterThenUnregister(502)
        _ = await WatchSignIn(store: store, client: stubClient).signIn()
        let json = String(decoding: try XCTUnwrap(defaults.data(forKey: "watch.pendingRemovals")), as: UTF8.self)
        XCTAssertFalse(json.contains("s3cret-pass"))
        XCTAssertFalse(json.contains("jwt"))
    }

    // MARK: - Signing out on the watch

    private func signOut(status: Int) async -> LiveWatchPBX {
        StubURLProtocol.handler = { _ in (status, Data()) }
        let pbx = LiveWatchPBX(
            store: store, session: makeWatchSession(store: store, client: stubClient),
            client: { stubClient("https://pbx.example.com") }, send: { _ in })
        await pbx.signOut()
        return pbx
    }

    func testSignOutWipesAtOnceWhateverThePbxSays() async {
        for status in [204, 404, 502, 500, 422] {
            store.save(testPayload())
            store.jwt = "jwt-old"
            store.pbxDeviceId = "d1"
            store.heldGeneration = 20
            _ = await signOut(status: status)
            XCTAssertNil(store.account, "status \(status)")
            XCTAssertNil(store.jwt)
            // The account is gone: the phone retries a removal, not the watch.
            XCTAssertTrue(store.pendingRemovals.entries.isEmpty, "status \(status)")
        }
    }

    // MARK: - Retry when the app next runs

    private func retry(_ status: Int, error: Error? = nil) -> WatchRemovalRetry {
        StubURLProtocol.handler = { _ in (status, Data()) }
        let session = makeWatchSession(store: store, client: stubClient)
        return WatchRemovalRetry(store: store, unregister: { deviceId, apiUrl in
            try await session.authorized {
                try await stubClient(apiUrl).unregisterDevice(jwt: $0, deviceId: deviceId)
            }
        })
    }

    func testRetryRemovesTheDeviceAndDequeuesOn204And404() async {
        for status in [204, 404] {
            store.pendingRemovals.add(PendingDeviceRemoval(deviceId: "d9", account: account))
            await retry(status).run()
            XCTAssertTrue(store.pendingRemovals.entries.isEmpty, "status \(status)")
            XCTAssertEqual(StubURLProtocol.requests.last?.body?["device_id"] as? String, "d9")
        }
    }

    func testRetryKeepsTheEntryOn502() async {
        store.pendingRemovals.add(PendingDeviceRemoval(deviceId: "d9", account: account))
        await retry(502).run()
        XCTAssertEqual(store.pendingRemovals.entries.map(\.deviceId), ["d9"])
    }

    func testRetryDropsAnEntryTheServerRefuses() async {
        store.pendingRemovals.add(PendingDeviceRemoval(deviceId: "d9", account: account))
        await retry(422).run()
        XCTAssertTrue(store.pendingRemovals.entries.isEmpty)
    }

    /// The account the entry belongs to is not the one held: the phone is the
    /// one that retries, so the entry goes without a request.
    func testRetryDropsAnEntryForAnotherAccount() async {
        let other = AccountIdentity(apiUrl: "https://pbx.example.com", tenantDomain: "acme.example.com",
                                    extensionNumber: "999")
        store.pendingRemovals.add(PendingDeviceRemoval(deviceId: "d9", account: other))
        await retry(204).run()
        XCTAssertTrue(store.pendingRemovals.entries.isEmpty)
        XCTAssertTrue(StubURLProtocol.requests.isEmpty)
    }

    func testRetryDropsAnEntryWhenNoAccountIsHeld() async {
        store.pendingRemovals.add(PendingDeviceRemoval(deviceId: "d9", account: account))
        store.wipe()
        store.pendingRemovals.add(PendingDeviceRemoval(deviceId: "d9", account: account))
        await retry(204).run()
        XCTAssertTrue(store.pendingRemovals.entries.isEmpty)
        XCTAssertTrue(StubURLProtocol.requests.isEmpty)
    }

    func testWipeDropsPendingEntries() {
        store.pendingRemovals.add(PendingDeviceRemoval(deviceId: "d9", account: account))
        store.wipe()
        XCTAssertTrue(store.pendingRemovals.entries.isEmpty)
    }
}
