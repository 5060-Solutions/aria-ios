@testable import AriaKit
import XCTest
@testable import AriaWatch

final class WatchPairingHandlerTests: XCTestCase {
    private var store: WatchAccountStore!
    private var replies: [[String: Any]] = []
    private var signInCalls = 0
    /// Best-effort unregisters: device id, JWT, API URL.
    private var unregistered: [[String]] = []
    private var accountChanges = 0

    override func setUp() {
        super.setUp()
        store = makeTestStore().0
        replies = []
        signInCalls = 0
        unregistered = []
        accountChanges = 0
    }

    override func tearDown() {
        store.wipe()
        super.tearDown()
    }

    private func handler(_ result: WatchSignInResult, onSignIn: @escaping () -> Void = {}) -> WatchPairingHandler {
        WatchPairingHandler(
            store: store,
            signIn: { [unowned self] in
                signInCalls += 1
                onSignIn()
                if case .signedIn(let id) = result {
                    store.jwt = "jwt-new"
                    store.pbxDeviceId = id
                }
                return result
            },
            reply: { [unowned self] in replies.append($0) },
            accountChanged: { [unowned self] in accountChanges += 1 },
            unregister: { [unowned self] in unregistered.append([$0, $1, $2]) })
    }

    private var lastResult: WatchPairResult? {
        replies.last.flatMap(WatchPairResult.from(message:))
    }

    func testAcceptedPairSavesSignsInAndReplies() async throws {
        await handler(.signedIn(deviceId: "d1")).handlePair(try testPayload(generation: 20).message())
        XCTAssertEqual(lastResult, WatchPairResult(generation: 20, deviceId: "d1", error: nil))
        XCTAssertEqual(store.account, testPayload(generation: 20))
        XCTAssertEqual(store.heldGeneration, 20)
        XCTAssertEqual(signInCalls, 1)
    }

    func testLateOrReplayedPairIsRejected() async throws {
        store.lastUnpairedGeneration = 10
        await handler(.signedIn(deviceId: "d1")).handlePair(try testPayload(generation: 10).message())
        XCTAssertEqual(lastResult, WatchPairResult(generation: 10, deviceId: nil, error: .rejected))
        XCTAssertNil(store.account)
        XCTAssertNil(store.heldGeneration)
        XCTAssertEqual(signInCalls, 0)
    }

    func testPairForAnotherAccountWipesFirst() async throws {
        store.save(testPayload(generation: 20, extensionNumber: "101"))
        store.jwt = "jwt-old"
        store.pbxDeviceId = "d-old"
        store.heldGeneration = 20
        var jwtAtSignIn: String? = "unset"
        var deviceAtSignIn: String? = "unset"
        let handler = handler(.signedIn(deviceId: "d2")) { [unowned self] in
            jwtAtSignIn = store.jwt
            deviceAtSignIn = store.pbxDeviceId
        }
        await handler.handlePair(try testPayload(generation: 30, extensionNumber: "102").message())
        XCTAssertNil(jwtAtSignIn)
        XCTAssertNil(deviceAtSignIn)
        XCTAssertEqual(store.account?.extensionNumber, "102")
        XCTAssertEqual(store.heldGeneration, 30)
        XCTAssertEqual(lastResult, WatchPairResult(generation: 30, deviceId: "d2", error: nil))
    }

    /// A refused re-login removes the password; the old ids and choices stay.
    /// A pair for another account must still wipe them.
    func testPairForAnotherAccountWipesLeftoversAfterARefusedRelogin() async throws {
        let (store, defaults) = makeTestStore()
        self.store = store
        store.save(testPayload(generation: 20, extensionNumber: "101"))
        store.jwt = "jwt-old"
        store.pbxDeviceId = "d-old"
        store.extensionId = "ext-old"
        store.tenantId = "tenant-old"
        store.heldGeneration = 20
        defaults.set("last-choice", forKey: UserDefaultsLastChoiceStore.key)
        KeychainStore.remove(KeychainStore.sipPasswordKey)
        XCTAssertNil(store.account)

        var leftoversAtSignIn: [String?] = []
        let handler = handler(.signedIn(deviceId: "d2")) { [unowned self] in
            leftoversAtSignIn = [store.pbxDeviceId, store.extensionId, store.tenantId,
                                 defaults.string(forKey: UserDefaultsLastChoiceStore.key)]
        }
        await handler.handlePair(try testPayload(generation: 30, extensionNumber: "102").message())
        XCTAssertEqual(leftoversAtSignIn.count, 4)
        XCTAssertTrue(leftoversAtSignIn.allSatisfy { $0 == nil }, "\(leftoversAtSignIn)")
        XCTAssertEqual(accountChanges, 1)
        XCTAssertEqual(store.account?.extensionNumber, "102")
    }

    func testSignInRefusedRepliesAndWipes() async throws {
        store.lastUnpairedGeneration = 5
        await handler(.needsPairing).handlePair(try testPayload(generation: 20).message())
        XCTAssertEqual(lastResult, WatchPairResult(generation: 20, deviceId: nil, error: .signInFailed))
        XCTAssertNil(store.account)
        XCTAssertNil(store.heldGeneration)
        XCTAssertEqual(store.lastUnpairedGeneration, 5)
    }

    func testNetworkKeepsAccountAndReplies() async throws {
        await handler(.network).handlePair(try testPayload(generation: 20).message())
        XCTAssertEqual(lastResult, WatchPairResult(generation: 20, deviceId: nil, error: .network))
        XCTAssertEqual(store.account, testPayload(generation: 20))
        XCTAssertEqual(store.heldGeneration, 20)
    }

    func testRetryAfterNetworkSignsInAndReplies() async throws {
        store.save(testPayload(generation: 20))
        store.heldGeneration = 20
        await handler(.signedIn(deviceId: nil)).retrySignInIfNeeded()
        XCTAssertEqual(signInCalls, 1)
        XCTAssertEqual(lastResult, WatchPairResult(generation: 20, deviceId: nil, error: nil))

        // Signed in now: nothing to retry.
        await handler(.signedIn(deviceId: nil)).retrySignInIfNeeded()
        XCTAssertEqual(signInCalls, 1)
    }

    /// A network failure is not final: the phone keeps publishing `paired`
    /// for the generation, which never wipes, and the watch's retry answers.
    func testNetworkFailureStaysRetryableWhileThePhoneWaits() async throws {
        await handler(.network).handlePair(try testPayload(generation: 20).message())
        handler(.network).handleState(try WatchPairingState(generation: 20, paired: true).context())
        XCTAssertEqual(store.account, testPayload(generation: 20))
        XCTAssertEqual(store.heldGeneration, 20)

        await handler(.signedIn(deviceId: "d1")).retrySignInIfNeeded()
        XCTAssertEqual(lastResult, WatchPairResult(generation: 20, deviceId: "d1", error: nil))
        XCTAssertEqual(store.pbxDeviceId, "d1")
        XCTAssertEqual(signInCalls, 2)
    }

    func testUnpairStateWipesAndRemembersGeneration() throws {
        store.save(testPayload(generation: 12))
        store.jwt = "jwt"
        store.heldGeneration = 12
        handler(.network).handleState(try WatchPairingState(generation: 12, paired: false).context())
        XCTAssertNil(store.account)
        XCTAssertNil(store.jwt)
        XCTAssertEqual(store.lastUnpairedGeneration, 12)
    }

    func testStaleUnpairDoesNotWipe() throws {
        store.save(testPayload(generation: 12))
        store.jwt = "jwt"
        store.heldGeneration = 12
        handler(.network).handleState(try WatchPairingState(generation: 11, paired: false).context())
        XCTAssertNotNil(store.account)
        XCTAssertEqual(store.jwt, "jwt")
        XCTAssertEqual(store.lastUnpairedGeneration, 0)
    }

    func testMalformedIsIgnored() async throws {
        store.save(testPayload(generation: 12))
        store.heldGeneration = 12
        let handler = handler(.signedIn(deviceId: "d1"))
        await handler.handlePair(["kind": "pair", "body": Data("not json".utf8)])
        await handler.handlePair(["kind": "pair"])
        handler.handleState(["pairing": Data("{".utf8)])
        handler.handleState([:])
        XCTAssertTrue(replies.isEmpty)
        XCTAssertEqual(signInCalls, 0)
        XCTAssertEqual(store.account, testPayload(generation: 12))
        XCTAssertEqual(store.heldGeneration, 12)
    }

    /// The phone's unpair for the same generation lands while the sign-in is
    /// out; the sign-in's late writes are dropped and nothing is answered.
    func testUnpairDuringSignInWins() async throws {
        var pairHandler: WatchPairingHandler!
        pairHandler = handler(.signedIn(deviceId: "d1")) {
            pairHandler.handleState(try! WatchPairingState(generation: 20, paired: false).context())
        }
        await pairHandler.handlePair(try testPayload(generation: 20).message())
        XCTAssertNil(store.jwt)
        XCTAssertNil(store.pbxDeviceId)
        XCTAssertNil(store.account)
        XCTAssertNil(store.heldGeneration)
        XCTAssertEqual(store.lastUnpairedGeneration, 20)
        XCTAssertTrue(replies.isEmpty)
    }

    // MARK: - Replays

    func testOlderPairThanTheHeldOneIsRejected() async throws {
        store.save(testPayload(generation: 20, password: "newer"))
        store.heldGeneration = 20
        await handler(.signedIn(deviceId: "d1")).handlePair(try testPayload(generation: 19, password: "older").message())
        XCTAssertEqual(lastResult, WatchPairResult(generation: 19, deviceId: nil, error: .rejected))
        XCTAssertEqual(store.account?.sipPassword, "newer")
        XCTAssertEqual(store.heldGeneration, 20)
        XCTAssertEqual(signInCalls, 0)
    }

    func testDuplicatePairIsSkippedWithoutAReply() async throws {
        store.save(testPayload(generation: 20))
        store.heldGeneration = 20
        await handler(.signedIn(deviceId: "d1")).handlePair(try testPayload(generation: 20).message())
        XCTAssertTrue(replies.isEmpty)
        XCTAssertEqual(signInCalls, 0)
        XCTAssertEqual(store.account, testPayload(generation: 20))
    }

    // MARK: - Another account

    /// A pair for another account while signed in: the screens see the wipe
    /// before the sign-in (no "ready" with the old account's state), and the
    /// new account has another generation.
    @MainActor
    func testDifferentAccountPairLeavesReadyAndChangesGeneration() async throws {
        store.save(testPayload(generation: 20, extensionNumber: "101"))
        store.jwt = "jwt-old"
        store.heldGeneration = 20
        let state = WatchState(store: store)
        XCTAssertEqual(state.status, .ready)
        XCTAssertEqual(state.generation, 20)

        var statusAtSignIn: WatchLineStatus?
        let handler = WatchPairingHandler(
            store: store,
            signIn: { [unowned self] in
                statusAtSignIn = await MainActor.run { state.status }
                store.jwt = "jwt-new"
                return .signedIn(deviceId: "d2")
            },
            reply: { _ in },
            accountChanged: { state.reload() },
            unregister: { _, _, _ in })
        await handler.handlePair(try testPayload(generation: 30, extensionNumber: "102").message())
        state.reload()

        XCTAssertEqual(statusAtSignIn, .unpaired)
        XCTAssertEqual(state.status, .ready)
        XCTAssertEqual(state.generation, 30)
    }

    func testSameAccountPairDoesNotReportAnAccountChange() async throws {
        store.save(testPayload(generation: 20))
        store.jwt = "jwt-old"
        store.heldGeneration = 20
        await handler(.signedIn(deviceId: "d1")).handlePair(try testPayload(generation: 30).message())
        XCTAssertEqual(accountChanges, 0)
        XCTAssertEqual(store.heldGeneration, 30)
    }

    // MARK: - Unpair removes a known device

    func testUnpairRemovesTheKnownDeviceBestEffort() throws {
        store.save(testPayload(generation: 12))
        store.jwt = "jwt"
        store.pbxDeviceId = "d1"
        store.heldGeneration = 12
        handler(.network).handleState(try WatchPairingState(generation: 12, paired: false).context())
        XCTAssertEqual(unregistered, [["d1", "jwt", "https://pbx.example.com"]])
        XCTAssertNil(store.account)
    }

    func testUnpairWithoutADeviceUnregistersNothing() throws {
        store.save(testPayload(generation: 12))
        store.jwt = "jwt"
        store.heldGeneration = 12
        handler(.network).handleState(try WatchPairingState(generation: 12, paired: false).context())
        XCTAssertTrue(unregistered.isEmpty)
        XCTAssertNil(store.account)
    }

    func testStaleUnpairUnregistersNothing() throws {
        store.save(testPayload(generation: 12))
        store.jwt = "jwt"
        store.pbxDeviceId = "d1"
        store.heldGeneration = 12
        handler(.network).handleState(try WatchPairingState(generation: 11, paired: false).context())
        XCTAssertTrue(unregistered.isEmpty)
    }
}
