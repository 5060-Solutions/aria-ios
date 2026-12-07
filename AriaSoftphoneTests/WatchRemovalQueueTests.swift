import AriaKit
import XCTest
@testable import AriaSoftphone

/// Removing the watch's PBX device: what a result does to the pending entry,
/// when a retry runs, and whose JWT it may use.
@MainActor
final class WatchRemovalQueueTests: XCTestCase {
    private static let acme = AccountIdentity(apiUrl: "https://api.example.com", tenantDomain: "acme.example.com",
                                              extensionNumber: "1001")
    private static let other = AccountIdentity(apiUrl: "https://api.example.com", tenantDomain: "acme.example.com",
                                               extensionNumber: "2002")

    private var suite = ""
    private var defaults: UserDefaults!
    private var store: PendingDeviceRemovals!
    private var signedIn: AccountIdentity? = WatchRemovalQueueTests.acme
    /// What the backend answers, next first.
    private var results: [Result<UnregisterOutcome, Error>] = []
    /// Every backend call: "session:<device>" or "captured:<device>:<jwt>".
    private var calls: [String] = []
    private var timers: [(delay: TimeInterval, run: @MainActor () -> Void)] = []

    override func setUp() async throws {
        suite = "WatchRemovalQueueTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        store = PendingDeviceRemovals(defaults: defaults, key: "removals")
        signedIn = Self.acme
        results = []
        calls = []
        timers = []
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
    }

    private func next() throws -> UnregisterOutcome {
        XCTAssertFalse(results.isEmpty, "unexpected backend call")
        return try results.removeFirst().get()
    }

    private func makeQueue() -> WatchRemovalQueue {
        WatchRemovalQueue(
            store: store,
            signedInAccount: { [unowned self] in signedIn },
            backend: .init(
                signedIn: { [unowned self] deviceId, _ in
                    calls.append("session:\(deviceId)")
                    return try next()
                },
                captured: { [unowned self] deviceId, jwt, _ in
                    calls.append("captured:\(deviceId):\(jwt)")
                    return try next()
                }),
            after: { [unowned self] delay, run in timers.append((delay, run)) })
    }

    private func fire(_ index: Int = 0) {
        timers.remove(at: index).run()
    }

    func testNoContentDequeues() async {
        results = [.success(.removed)]
        let queue = makeQueue()
        queue.enqueue(deviceId: "d1", account: Self.acme)
        await queue.idle()
        XCTAssertEqual(calls, ["session:d1"])
        XCTAssertTrue(store.entries.isEmpty)
        XCTAssertTrue(timers.isEmpty)
    }

    func testRejectedDropsTheEntry() async {
        results = [.success(.rejected(status: 422))]
        let queue = makeQueue()
        queue.enqueue(deviceId: "d1", account: Self.acme)
        await queue.idle()
        XCTAssertTrue(store.entries.isEmpty)
        XCTAssertTrue(timers.isEmpty)
    }

    func testRetryKeepsTheEntryAndBacksOff() async {
        results = Array(repeating: .success(.retry), count: 4)
        let queue = makeQueue()
        queue.enqueue(deviceId: "d1", account: Self.acme)
        await queue.idle()
        XCTAssertEqual(store.entries.map(\.deviceId), ["d1"])
        XCTAssertEqual(timers.map(\.delay), [2])
        fire()
        await queue.idle()
        XCTAssertEqual(timers.map(\.delay), [10])
        fire()
        await queue.idle()
        XCTAssertEqual(timers.map(\.delay), [30])
        fire()
        await queue.idle()
        // The schedule is spent: only a foreground or a network change tries again.
        XCTAssertTrue(timers.isEmpty)
        XCTAssertEqual(calls.count, 4)
        XCTAssertEqual(store.entries.map(\.deviceId), ["d1"])
    }

    func testTheBackoffEndsWhenTheRetrySucceeds() async {
        results = [.success(.retry), .success(.removed)]
        let queue = makeQueue()
        queue.enqueue(deviceId: "d1", account: Self.acme)
        await queue.idle()
        fire()
        await queue.idle()
        XCTAssertTrue(store.entries.isEmpty)
        XCTAssertTrue(timers.isEmpty)
    }

    /// Foreground and a network change both come in as `retryAll`.
    func testRetryAllTriesAgainAndRestartsTheSchedule() async {
        results = [.success(.retry), .success(.retry), .success(.removed)]
        let queue = makeQueue()
        queue.enqueue(deviceId: "d1", account: Self.acme)
        await queue.idle()
        queue.retryAll()
        await queue.idle()
        XCTAssertEqual(calls.count, 2)
        queue.retryAll()
        await queue.idle()
        XCTAssertEqual(calls.count, 3)
        XCTAssertTrue(store.entries.isEmpty)
    }

    func testAnEntryOutlivesTheQueue() async {
        results = [.success(.retry)]
        let first = makeQueue()
        first.enqueue(deviceId: "d1", account: Self.acme)
        await first.idle()
        let relaunched = makeQueue()
        await relaunched.idle()
        results = [.success(.removed)]
        relaunched.retryAll()
        await relaunched.idle()
        XCTAssertEqual(calls, ["session:d1", "session:d1"])
        XCTAssertTrue(store.entries.isEmpty)
    }

    func testATransportFailureDuringReloginIsARetry() async {
        results = [.failure(URLError(.notConnectedToInternet))]
        let queue = makeQueue()
        queue.enqueue(deviceId: "d1", account: Self.acme)
        await queue.idle()
        XCTAssertEqual(store.entries.map(\.deviceId), ["d1"])
        XCTAssertEqual(timers.map(\.delay), [2])
    }

    /// The account signed out: the JWT captured then serves the in-session
    /// attempts, then the entry waits.
    func testASignedOutAccountUsesTheCapturedJwtForTheSession() async {
        signedIn = nil
        results = [.success(.retry), .success(.retry), .success(.retry), .success(.retry)]
        let queue = makeQueue()
        queue.enqueue(deviceId: "d1", account: Self.acme, capturedJwt: "jwt-old")
        await queue.idle()
        for _ in 0..<3 {
            fire()
            await queue.idle()
        }
        XCTAssertEqual(calls, Array(repeating: "captured:d1:jwt-old", count: 4))
        XCTAssertTrue(timers.isEmpty)
        // Spent: a foreground does not use the JWT again.
        queue.retryAll()
        await queue.idle()
        XCTAssertEqual(calls.count, 4)
        XCTAssertEqual(store.entries.map(\.deviceId), ["d1"])
    }

    func testTheEntryWaitsUntilTheSameAccountSignsBackIn() async {
        signedIn = nil
        let queue = makeQueue()
        queue.enqueue(deviceId: "d1", account: Self.acme)
        await queue.idle()
        XCTAssertTrue(calls.isEmpty)
        XCTAssertEqual(store.entries.map(\.deviceId), ["d1"])

        signedIn = Self.acme
        results = [.success(.removed)]
        queue.retryAll()
        await queue.idle()
        XCTAssertEqual(calls, ["session:d1"])
        XCTAssertTrue(store.entries.isEmpty)
    }

    /// Another account's session never carries this account's removal.
    func testADifferentAccountNeverRemovesTheDevice() async {
        signedIn = Self.other
        let queue = makeQueue()
        queue.enqueue(deviceId: "d1", account: Self.acme)
        queue.retryAll()
        await queue.idle()
        XCTAssertTrue(calls.isEmpty)
        XCTAssertEqual(store.entries.first?.account, Self.acme)
    }

    func testAnExpiredCapturedJwtLeavesTheEntryWaiting() async {
        signedIn = nil
        results = [.failure(PbxApiClient.ApiError.httpError(statusCode: 401, message: ""))]
        let queue = makeQueue()
        queue.enqueue(deviceId: "d1", account: Self.acme, capturedJwt: "jwt-old")
        await queue.idle()
        XCTAssertTrue(timers.isEmpty)
        XCTAssertEqual(store.entries.map(\.deviceId), ["d1"])
        queue.retryAll()
        await queue.idle()
        XCTAssertEqual(calls.count, 1)
    }

    func testTheStoredEntryHoldsNoJwt() async throws {
        signedIn = nil
        results = [.success(.retry)]
        let queue = makeQueue()
        queue.enqueue(deviceId: "d1", account: Self.acme, capturedJwt: "jwt-secret")
        await queue.idle()
        let json = String(decoding: try XCTUnwrap(defaults.data(forKey: "removals")), as: UTF8.self)
        XCTAssertFalse(json.contains("jwt-secret"))
    }
}
