@testable import AriaKit
import XCTest
@testable import AriaWatch

final class WatchSessionTests: XCTestCase {
    private var store: WatchAccountStore!

    override func setUp() {
        super.setUp()
        StubURLProtocol.reset()
        store = makeTestStore().0
    }

    override func tearDown() {
        store.wipe()
        StubURLProtocol.reset()
        super.tearDown()
    }

    private func getMe(_ session: PbxSession) async throws {
        let client = stubClient("https://pbx.example.com")
        _ = try await session.authorized { jwt in
            try await client.send("GET", path: "/api/v1/me", token: jwt)
        }
    }

    func testAccountJSONHoldsNoPassword() throws {
        let (store, defaults) = makeTestStore()
        store.save(testPayload(password: "s3cret-pass"))
        let data = try XCTUnwrap(defaults.data(forKey: "watch.account"))
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("s3cret-pass"))
        XCTAssertEqual(store.account, testPayload(password: "s3cret-pass"))
        store.wipe()
        XCTAssertNil(store.account)
    }

    func testWipeKeepsLastUnpairedGeneration() {
        store.save(testPayload())
        store.jwt = "jwt"
        store.heldGeneration = 20
        store.lastUnpairedGeneration = 9
        store.wipe()
        XCTAssertNil(store.account)
        XCTAssertNil(store.jwt)
        XCTAssertNil(store.heldGeneration)
        XCTAssertEqual(store.lastUnpairedGeneration, 9)
    }

    func testReloginOnceOn401() async throws {
        store.save(testPayload())
        store.jwt = "jwt-old"
        StubURLProtocol.handler = { request in
            if request.url!.path.hasSuffix("/extension-login") { return (200, Data(loginJSON.utf8)) }
            let auth = request.value(forHTTPHeaderField: "Authorization")
            return auth == "Bearer jwt-new" ? (200, Data("{}".utf8)) : (401, Data("{}".utf8))
        }
        try await getMe(makeWatchSession(store: store, client: stubClient))
        XCTAssertEqual(StubURLProtocol.requests.map(\.path),
                       ["/api/v1/me", "/api/v1/auth/extension-login", "/api/v1/me"])
        XCTAssertEqual(store.jwt, "jwt-new")
        XCTAssertFalse(store.needsPairing)
    }

    private func assertRefusal(status: Int) async throws {
        store.save(testPayload())
        store.jwt = "jwt-old"
        store.heldGeneration = 20
        var sent: [[String: Any]] = []
        StubURLProtocol.handler = { request in
            request.url!.path.hasSuffix("/extension-login")
                ? (status, Data(#"{"error":"no"}"#.utf8)) : (401, Data("{}".utf8))
        }
        let session = makeWatchSession(store: store, client: stubClient, send: { sent.append($0) })
        do {
            try await getMe(session)
            XCTFail("expected notSignedIn")
        } catch PbxSessionError.notSignedIn {
        }
        XCTAssertTrue(store.needsPairing)
        XCTAssertNil(store.jwt)
        // The password goes, and the phone hears so its switch turns off.
        XCTAssertNil(KeychainStore.get(KeychainStore.sipPasswordKey))
        XCTAssertNil(store.account)
        XCTAssertEqual(sent.compactMap(WatchPairResult.from(message:)),
                       [WatchPairResult(generation: 20, deviceId: nil, error: .signInFailed)])
        let logins = StubURLProtocol.requests.filter { $0.path.hasSuffix("/extension-login") }
        XCTAssertEqual(logins.count, 1)

        // No loop: the next call fails without a request.
        StubURLProtocol.requests = []
        do {
            try await getMe(session)
            XCTFail("expected notSignedIn")
        } catch PbxSessionError.notSignedIn {
        }
        XCTAssertEqual(StubURLProtocol.requests.count, 0)
        XCTAssertEqual(sent.count, 1)
    }

    func testReloginRefusedMeansNeedsPairing() async throws {
        try await assertRefusal(status: 401)
    }

    func testTwoFactorRefusalMeansNeedsPairing() async throws {
        try await assertRefusal(status: 403)
    }

    func testNoAccountMeansNeedsPairing() async throws {
        let session = makeWatchSession(store: store, client: stubClient)
        do {
            try await getMe(session)
            XCTFail("expected notSignedIn")
        } catch PbxSessionError.notSignedIn {
        }
        XCTAssertEqual(StubURLProtocol.requests.count, 0)
    }

    func testSignOutUnregistersTellsThePhoneAndWipes() async throws {
        store.save(testPayload())
        store.jwt = "jwt-old"
        store.pbxDeviceId = "d1"
        store.heldGeneration = 20
        var sent: [[String: Any]] = []
        let pbx = LiveWatchPBX(
            store: store, session: makeWatchSession(store: store, client: stubClient),
            client: { stubClient("https://pbx.example.com") }, send: { sent.append($0) })
        await pbx.signOut()
        XCTAssertEqual(StubURLProtocol.requests.map(\.path), ["/api/v1/devices/unregister"])
        XCTAssertEqual(StubURLProtocol.requests.first?.body?["device_id"] as? String, "d1")
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(WatchPairingState.fromSignedOut(message: sent[0]),
                       WatchPairingState(generation: 20, paired: false))
        XCTAssertNil(store.account)
        XCTAssertNil(store.jwt)
        XCTAssertEqual(store.lastUnpairedGeneration, 20)
    }

    /// Voicemail audio left in the temporary directory (the app was killed
    /// mid-playback) goes with the account.
    func testWipeDeletesVoicemailAudio() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("wipe-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let audio = directory.appendingPathComponent("voicemail-m1.m4a")
        let other = directory.appendingPathComponent("other.txt")
        try Data("audio".utf8).write(to: audio)
        try Data("keep".utf8).write(to: other)
        let suite = "watch-tests-\(UUID().uuidString)"
        let store = WatchAccountStore(
            defaults: UserDefaults(suiteName: suite)!,
            glance: GlanceStore(defaults: UserDefaults(suiteName: suite + ".glance")!, reload: {}),
            temporaryDirectory: directory)
        store.save(testPayload())
        store.wipe()
        XCTAssertFalse(FileManager.default.fileExists(atPath: audio.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))
    }
}
