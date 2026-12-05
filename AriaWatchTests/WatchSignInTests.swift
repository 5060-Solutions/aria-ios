import AriaKit
import XCTest
@testable import AriaWatch

final class WatchSignInTests: XCTestCase {
    private var store: WatchAccountStore!

    override func setUp() {
        super.setUp()
        StubURLProtocol.reset()
        store = makeTestStore().0
        store.save(testPayload())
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
}
