@testable import AriaKit
import XCTest
@testable import AriaWatch

final class WatchSignInTests: XCTestCase {
    private var store: WatchAccountStore!

    override func setUp() {
        super.setUp()
        StubURLProtocol.reset()
        store = makeTestStore().0
        store.save(testPayload())
        store.heldGeneration = 20
    }

    override func tearDown() {
        store.wipe()
        StubURLProtocol.reset()
        super.tearDown()
    }

    private func respond(register status: Int, _ body: String) {
        StubURLProtocol.handler = { request in
            request.url!.path.hasSuffix("/extension-login")
                ? (200, Data(loginJSON.utf8)) : (status, Data(body.utf8))
        }
    }

    private func signIn() async -> WatchSignInResult {
        await WatchSignIn(store: store, client: stubClient).signIn()
    }

    func testRegistersAsWatchOS() async {
        respond(register: 200, #"{"device_id":"d1"}"#)
        let result = await signIn()
        XCTAssertEqual(result, .signedIn(deviceId: "d1"))
        let register = StubURLProtocol.requests.first { $0.path == "/api/v1/devices/register" }
        XCTAssertEqual(register?.body?["platform"] as? String, WatchPlatform.platform)
        XCTAssertEqual(register?.body?["device_name"] as? String, WatchPlatform.deviceName)
        XCTAssertEqual(register?.body?["app_version"] as? String, WatchPlatform.appVersion)
        XCTAssertNotNil(register?.body?["app_version"])
        XCTAssertTrue(WatchPlatform.deviceName.hasPrefix("Apple Watch"))
        XCTAssertNil(WatchPlatform.deviceName.firstIndex(where: { "(),;".contains($0) }))
        XCTAssertEqual(register?.headers["Authorization"], "Bearer jwt-new")
        XCTAssertEqual(store.jwt, "jwt-new")
        XCTAssertEqual(store.extensionId, "e1")
        XCTAssertEqual(store.tenantId, "t1")
        XCTAssertEqual(store.pbxDeviceId, "d1")
        XCTAssertFalse(store.deviceRegistrationRefused)
    }

    func testPlatformRefusedStillSignsIn() async {
        respond(register: 400, #"{"error":"invalid platform"}"#)
        let result = await signIn()
        XCTAssertEqual(result, .signedIn(deviceId: nil))
        XCTAssertEqual(store.jwt, "jwt-new")
        XCTAssertNil(store.pbxDeviceId)
        XCTAssertTrue(store.deviceRegistrationRefused)
    }

    func testGatewayTokenUnavailableKeepsDevice() async {
        respond(register: 502, #"{"error":"gateway down","device_id":"d1"}"#)
        let result = await signIn()
        XCTAssertEqual(result, .signedIn(deviceId: "d1"))
        XCTAssertEqual(store.pbxDeviceId, "d1")
    }

    func testWrongPasswordNeedsPairing() async {
        StubURLProtocol.respond(401, #"{"error":"bad credentials"}"#)
        let result = await signIn()
        XCTAssertEqual(result, .needsPairing)
        XCTAssertNotNil(store.account)
        XCTAssertNil(store.jwt)
        XCTAssertNil(store.extensionId)
        XCTAssertNil(store.tenantId)
        XCTAssertNil(store.pbxDeviceId)
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
    }

    func testOfflineIsNetwork() async {
        StubURLProtocol.failure = URLError(.notConnectedToInternet)
        let result = await signIn()
        XCTAssertEqual(result, .network)
        XCTAssertNotNil(store.account)
        XCTAssertNil(store.jwt)
        XCTAssertFalse(store.needsPairing)
    }

    func testOtherClientErrorNeedsPairing() async {
        StubURLProtocol.respond(404, #"{"error":"no such tenant"}"#)
        let result = await signIn()
        XCTAssertEqual(result, .needsPairing)
        XCTAssertNil(store.jwt)
    }

    func testServerErrorIsNetwork() async {
        StubURLProtocol.respond(503, #"{"error":"down"}"#)
        let result = await signIn()
        XCTAssertEqual(result, .network)
        XCTAssertNotNil(store.account)
        XCTAssertFalse(store.needsPairing)
    }

    /// An unpair (wipe) lands while the login is out: the late JWT is not kept
    /// and no device is registered.
    func testUnpairDuringLoginKeepsNothing() async {
        let store = store!
        StubURLProtocol.handler = { request in
            store.wipe()
            return request.url!.path.hasSuffix("/extension-login")
                ? (200, Data(loginJSON.utf8)) : (200, Data(#"{"device_id":"d1"}"#.utf8))
        }
        let result = await signIn()
        XCTAssertEqual(result, .needsPairing)
        XCTAssertNil(store.jwt)
        XCTAssertNil(store.extensionId)
        XCTAssertNil(store.tenantId)
        XCTAssertNil(store.pbxDeviceId)
        XCTAssertEqual(StubURLProtocol.requests.map(\.path), ["/api/v1/auth/extension-login"])
    }

    /// An unpair lands while the device registration is out: the new device
    /// row is taken away again and its id not kept.
    func testUnpairDuringRegisterUnregistersTheNewDevice() async {
        let store = store!
        StubURLProtocol.handler = { request in
            switch request.url!.path {
            case "/api/v1/auth/extension-login": return (200, Data(loginJSON.utf8))
            case "/api/v1/devices/register":
                store.wipe()
                return (200, Data(#"{"device_id":"d1"}"#.utf8))
            default: return (200, Data("{}".utf8))
            }
        }
        let result = await signIn()
        XCTAssertEqual(result, .needsPairing)
        XCTAssertNil(store.pbxDeviceId)
        XCTAssertEqual(StubURLProtocol.requests.map(\.path),
                       ["/api/v1/auth/extension-login", "/api/v1/devices/register", "/api/v1/devices/unregister"])
        XCTAssertEqual(StubURLProtocol.requests.last?.body?["device_id"] as? String, "d1")
    }
}
