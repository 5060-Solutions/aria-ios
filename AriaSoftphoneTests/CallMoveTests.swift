import AriaKit
import XCTest
import CallKit
@testable import AriaSoftphone

/// Moving a call between the user's devices, against the contract's shapes.
final class CallMoveTests: XCTestCase {
    private let activeJSON = """
    [{"id":"c1","state":"active","direction":"inbound",
      "remote":{"number":"+13035550100","name":null},
      "started_at":"2026-11-25T22:00:00Z",
      "device":{"registration_id":"r-desk","label":"Desk phone","user_agent":"Yealink","transport":"tls"},
      "sip_call_id":"abc@pbx"}]
    """

    private func call(id: String = "c1", reg: String = "r-desk", sip: String? = "abc@pbx",
                      state: String = "active", started: TimeInterval = 0) -> UserCall {
        UserCall(id: id, state: state, direction: "inbound",
                 remote: .init(number: "+13035550100", name: "Ada"),
                 startedAt: Date(timeIntervalSince1970: started),
                 device: .init(registrationId: reg, label: "Desk phone", userAgent: nil, transport: nil),
                 sipCallId: sip)
    }

    // MARK: Wire

    func testActiveCallsDecodeAndPostsToTheRightPath() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.respond(200, activeJSON)
        let client = PbxApiClient(baseUrl: "https://api.example.com", session: StubURLProtocol.session())
        let calls = try await client.activeCalls(jwt: "jwt")
        XCTAssertEqual(calls.first?.id, "c1")
        XCTAssertEqual(calls.first?.device.label, "Desk phone")
        XCTAssertEqual(calls.first?.remoteDisplay, "+13035550100")
        XCTAssertEqual(calls.first?.startedAt, ISO8601DateFormatter().date(from: "2026-11-25T22:00:00Z"))
        XCTAssertEqual(StubURLProtocol.requests.first?.url.path, "/api/v1/me/calls/active")
    }

    func testCurrentDeviceSendsTheSipInstance() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.respond(200, #"{"registration_id":"r-me","label":"Aria iOS","user_agent":"x","transport":"tls","online":true}"#)
        let client = PbxApiClient(baseUrl: "https://api.example.com", session: StubURLProtocol.session())
        let device = try await client.currentDevice(jwt: "jwt", sipInstance: "urn:uuid:1234")
        XCTAssertEqual(device.registrationId, "r-me")
        let sent = try XCTUnwrap(StubURLProtocol.requests.first)
        XCTAssertEqual(sent.url.path, "/api/v1/me/devices/current")
        XCTAssertTrue(sent.url.absoluteString.contains("sip_instance=urn:uuid:1234") ||
                      sent.url.absoluteString.contains("sip_instance=urn%3Auuid%3A1234"))
    }

    func testMoveReturnsTheMoveIdAndSendsTheTarget() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.respond(202, #"{"move_id":"m-1"}"#)
        let client = PbxApiClient(baseUrl: "https://api.example.com", session: StubURLProtocol.session())
        let moveId = try await client.moveCall(jwt: "jwt", callId: "c1", toRegistrationId: "r-me")
        XCTAssertEqual(moveId, "m-1")
        let sent = try XCTUnwrap(StubURLProtocol.requests.first)
        XCTAssertEqual(sent.method, "POST")
        XCTAssertEqual(sent.url.path, "/api/v1/me/calls/c1/move")
        XCTAssertEqual(sent.body?["to_registration_id"] as? String, "r-me")
    }

    func testMoveRefusalsSurfaceTheirStatus() async {
        for status in [404, 409, 422] {
            StubURLProtocol.reset()
            StubURLProtocol.respond(status, #"{"error":"no"}"#)
            let client = PbxApiClient(baseUrl: "https://api.example.com", session: StubURLProtocol.session())
            do {
                _ = try await client.moveCall(jwt: "jwt", callId: "c1", toRegistrationId: "r")
                XCTFail("expected \(status)")
            } catch {
                guard case PbxApiClient.ApiError.httpError(let code, _) = error else { return XCTFail("\(error)") }
                XCTAssertEqual(code, status)
                XCTAssertFalse(CallMoveModel.describe(error).isEmpty)
            }
        }
    }

    // MARK: Events

    func testParsesTheThreeEvents() {
        let active = #"{"type":"call_active_elsewhere","call":{"id":"c1","state":"held","direction":"outbound","remote":{"number":"1","name":"A"},"started_at":"2026-11-25T22:00:00.5Z","device":{"registration_id":"r1","label":"Desk"},"sip_call_id":null}}"#
        guard case .activeElsewhere(let parsed)? = CallMoveEvent.parse(active) else { return XCTFail("active") }
        XCTAssertEqual(parsed.state, "held")
        XCTAssertEqual(CallMoveEvent.parse(#"{"type":"call_moved","call_id":"c1","from_registration_id":"a","to_registration_id":"b"}"#),
                       .moved(callId: "c1", from: "a", to: "b"))
        XCTAssertEqual(CallMoveEvent.parse(#"{"type":"call_ended","call_id":"c1"}"#), .ended(callId: "c1"))
        XCTAssertNil(CallMoveEvent.parse(#"{"type":"sms_received"}"#))
        XCTAssertNil(CallMoveEvent.parse("not json"))
    }

    // MARK: Rules

    func testBannerIgnoresTheAppsOwnCallByRegistration() {
        let own = call(reg: "r-me", sip: nil)
        XCTAssertNil(CallMoveRules.elsewhereCall(in: [own], ownRegistrationId: "r-me", hasLocalCall: false))
        let other = call(id: "c2", reg: "r-desk")
        XCTAssertEqual(CallMoveRules.elsewhereCall(in: [own, other], ownRegistrationId: "r-me", hasLocalCall: false)?.id, "c2")
    }

    func testBannerIgnoresTheAppsOwnCallBySipCallId() {
        let mine = call(reg: "r-desk", sip: "leg-1")
        XCTAssertNil(CallMoveRules.elsewhereCall(in: [mine], ownRegistrationId: nil, ownCallIds: ["leg-1"], hasLocalCall: false))
    }

    func testNoBannerWhileACallIsUpHere() {
        XCTAssertNil(CallMoveRules.elsewhereCall(in: [call()], ownRegistrationId: "r-me", hasLocalCall: true))
    }

    func testBannerPrefersATalkingCall() {
        let held = call(id: "held", state: "held", started: 1)
        let active = call(id: "act", state: "active", started: 2)
        XCTAssertEqual(CallMoveRules.elsewhereCall(in: [held, active], ownRegistrationId: "r-me", hasLocalCall: false)?.id, "act")
    }

    func testMoveTargetsAreOtherOnlineDevices() {
        func device(_ id: String, online: Bool) -> UserDevice {
            UserDevice(registrationId: id, label: id, userAgent: nil, transport: nil, online: online)
        }
        let targets = CallMoveRules.targets([device("me", online: true), device("a", online: true), device("b", online: false)],
                                            ownRegistrationId: "me")
        XCTAssertEqual(targets.map(\.registrationId), ["a"])
    }

    func testSipInstanceIsAUuidUrn() {
        XCTAssertEqual(CallMoveRules.sipInstance(deviceId: "6F1C2A9E-1111-4222-8333-944455556666"),
                       "urn:uuid:6f1c2a9e-1111-4222-8333-944455556666")
        XCTAssertEqual(CallMoveRules.sipInstance(deviceId: "dev-1"), "dev-1")
    }

    // MARK: Pending moves

    func testAMoveIsConsumedOnce() {
        let store = PendingMoveStore()
        let began = Date(timeIntervalSince1970: 100)
        store.register(moveId: "m1", callStartedAt: began, fromLabel: "Desk")
        XCTAssertEqual(store.consume(moveId: "m1")?.callStartedAt, began)
        XCTAssertNil(store.consume(moveId: "m1"), "a replayed push is an ordinary call")
        XCTAssertNil(store.consume(moveId: "other"))
    }

    func testAMoveExpires() {
        let store = PendingMoveStore()
        let t0 = Date()
        store.register(moveId: "m1", callStartedAt: t0, fromLabel: "Desk", now: t0)
        XCTAssertEqual(PendingMoveStore.lifetime, 30)
        XCTAssertNil(store.consume(moveId: "m1", now: t0.addingTimeInterval(PendingMoveStore.lifetime + 1)))
    }

    // MARK: Push

    func testPushCarriesTheMoveId() throws {
        let configured = "https://push.example.com"
        for (key, from) in [("moveId", "moveFrom"), ("move_id", "move_from")] {
            let payload: [AnyHashable: Any] = ["callToken": "t", "callerUri": "1", key: "m-9", from: "Desk"]
            let push = try IncomingPush.parse(payload, configuredGateway: configured).get()
            XCTAssertEqual(push.moveId, "m-9")
            XCTAssertEqual(push.moveFrom, "Desk")
        }
        XCTAssertNil(try IncomingPush.parse(["callToken": "t"], configuredGateway: configured).get().moveId)
    }

    func testAnUnrequestedMoveRingsLabelledWithItsSource() {
        XCTAssertEqual(CallMoveLabel.unrequested(name: "Ada", from: "Desk"), "Ada · Moving call from Desk")
    }

    // MARK: Call

    func testAMovedCallCountsFromTheOriginalStart() {
        var moved = ActiveCall(uuid: UUID(), callToken: "t", remoteUri: "1", remoteName: nil, direction: .inbound, state: .connected)
        moved.connectedAt = Date()
        XCTAssertLessThan(moved.duration, 2)
        moved.originalStartedAt = Date().addingTimeInterval(-600)
        XCTAssertGreaterThan(moved.duration, 599)
    }

    // MARK: Model

    private final class FakeBackend: CallMoveBackend {
        var calls: [UserCall] = []
        var all: [UserDevice] = []
        var own = UserDevice(registrationId: "r-me", label: "Aria iOS", userAgent: nil, transport: nil, online: true)
        var moveResult: Result<String, Error> = .success("m-1")
        var moved: [(String, String)] = []
        var instances: [String] = []

        func activeCalls() async throws -> [UserCall] { calls }
        func devices() async throws -> [UserDevice] { all }
        func currentDevice(sipInstance: String) async throws -> UserDevice { instances.append(sipInstance); return own }
        func move(callId: String, to registrationId: String) async throws -> String {
            moved.append((callId, registrationId))
            return try moveResult.get()
        }
        var statuses: [Result<MoveStatus, Error>] = []
        var polls = 0
        func moveStatus(moveId: String) async throws -> MoveStatus {
            polls += 1
            guard !statuses.isEmpty else { return MoveStatus(status: .pending, detail: nil) }
            return try (statuses.count > 1 ? statuses.removeFirst() : statuses[0]).get()
        }
        func eventStreamRequest() async throws -> URLRequest? { nil }
    }

    /// A clock the test advances; sleepers wake when it passes their deadline.
    @MainActor private final class FakeClock {
        private var now: TimeInterval = 0
        private var waiters: [(id: Int, deadline: TimeInterval, cont: CheckedContinuation<Void, Never>)] = []
        private var nextId = 0

        func sleep(_ seconds: TimeInterval) async throws {
            let id = nextId
            nextId += 1
            let deadline = now + seconds
            await withTaskCancellationHandler {
                await withCheckedContinuation { cont in
                    waiters.append((id, deadline, cont))
                }
            } onCancel: {
                Task { @MainActor in self.wake { $0.id == id } }
            }
            try Task.checkCancellation()
        }

        /// Move time forward 1 s at a time, letting woken tasks run.
        func advance(by seconds: Int) async {
            await settle()
            for _ in 0..<seconds {
                now += 1
                wake { $0.deadline <= self.now }
                await settle()
            }
        }

        func settle() async {
            for _ in 0..<30 { await Task.yield() }
        }

        private func wake(_ matches: ((id: Int, deadline: TimeInterval, cont: CheckedContinuation<Void, Never>)) -> Bool) {
            let due = waiters.filter(matches)
            waiters.removeAll { w in due.contains { $0.id == w.id } }
            for w in due { w.cont.resume() }
        }
    }

    @MainActor private func model(_ backend: FakeBackend, store: PendingMoveStore, clock: FakeClock) -> CallMoveModel {
        let model = CallMoveModel(backend: backend, pending: store, sleeper: { try await clock.sleep($0) })
        model.hasLocalCall = { false }
        model.deviceId = { "6f1c2a9e-1111-4222-8333-944455556666" }
        model.isSignedIn = { true }
        return model
    }

    @MainActor private func model(_ backend: FakeBackend, store: PendingMoveStore) -> CallMoveModel {
        model(backend, store: store, clock: FakeClock())
    }
    @MainActor func testRefreshOffersOnlyOtherDevicesCalls() async {
        let backend = FakeBackend()
        backend.calls = [call(id: "mine", reg: "r-me", sip: nil), call(id: "theirs", reg: "r-desk")]
        let model = model(backend, store: PendingMoveStore())
        await model.refresh()
        XCTAssertEqual(model.elsewhere?.id, "theirs")
        XCTAssertEqual(backend.instances, ["urn:uuid:6f1c2a9e-1111-4222-8333-944455556666"])
    }

    @MainActor func testMoveHereKeepsTheMoveId() async {
        let backend = FakeBackend()
        let store = PendingMoveStore()
        let model = model(backend, store: store)
        let target = call(id: "c9", started: 500)
        await model.moveHere(target)
        XCTAssertEqual(backend.moved.first?.0, "c9")
        XCTAssertEqual(backend.moved.first?.1, "r-me")
        let entry = store.consume(moveId: "m-1")
        XCTAssertEqual(entry?.callStartedAt, Date(timeIntervalSince1970: 500))
        XCTAssertEqual(entry?.fromLabel, "Desk phone")
    }

    @MainActor func testAFailedMoveRegistersNothingAndSaysWhy() async {
        let backend = FakeBackend()
        backend.moveResult = .failure(PbxApiClient.ApiError.httpError(statusCode: 409, message: ""))
        let store = PendingMoveStore()
        let model = model(backend, store: store)
        await model.moveHere(call())
        XCTAssertNotNil(model.errorMessage)
        XCTAssertNil(store.consume(moveId: "m-1"))
    }

    @MainActor func testMoveToSendsThisPhonesCallToTheChosenDevice() async {
        let backend = FakeBackend()
        backend.calls = [call(id: "mine", reg: "r-me", sip: nil)]
        let model = model(backend, store: PendingMoveStore())
        let tablet = UserDevice(registrationId: "r-tab", label: "iPad", userAgent: nil, transport: nil, online: true)
        let ok = await model.moveOwnCall(to: tablet)
        XCTAssertTrue(ok)
        XCTAssertEqual(backend.moved.first?.0, "mine")
        XCTAssertEqual(backend.moved.first?.1, "r-tab")
        XCTAssertEqual(model.takeMovedAway(), "iPad")
        XCTAssertNil(model.takeMovedAway(), "once")
    }

    @MainActor func testMoveToWithoutAPbxCallDoesNothing() async {
        let backend = FakeBackend()
        let model = model(backend, store: PendingMoveStore())
        let ok = await model.moveOwnCall(to: UserDevice(registrationId: "x", label: nil, userAgent: nil, transport: nil, online: true))
        XCTAssertFalse(ok)
        XCTAssertTrue(backend.moved.isEmpty)
    }

    @MainActor func testEventsUpdateTheBanner() async {
        let backend = FakeBackend()
        let model = model(backend, store: PendingMoveStore())
        _ = await model.ownRegistration()
        model.handle(.activeElsewhere(call(id: "c1")))
        XCTAssertEqual(model.elsewhere?.id, "c1")
        model.handle(.ended(callId: "c1"))
        XCTAssertNil(model.elsewhere)
    }

    @MainActor func testDismissingHidesThatCallOnly() async {
        let model = model(FakeBackend(), store: PendingMoveStore())
        model.handle(.activeElsewhere(call(id: "c1")))
        model.dismissBanner()
        XCTAssertNil(model.elsewhere)
        model.handle(.activeElsewhere(call(id: "c1")))
        XCTAssertNil(model.elsewhere)
        model.handle(.activeElsewhere(call(id: "c2")))
        XCTAssertEqual(model.elsewhere?.id, "c2")
    }

    @MainActor func testMovedNoticeNamesTheDevice() {
        let model = model(FakeBackend(), store: PendingMoveStore())
        model.showMoved(to: "iPad")
        XCTAssertEqual(model.notice?.message, "Moved to iPad")
    }

    // MARK: Pending move

    private static let failedText = "Couldn't move the call"

    /// "Move here" accepted with move id m-1 on call c1.
    @MainActor private func movingHere(_ backend: FakeBackend, _ clock: FakeClock, _ store: PendingMoveStore) async -> CallMoveModel {
        let model = model(backend, store: store, clock: clock)
        await model.moveHere(call(id: "c1"))
        XCTAssertEqual(model.pendingMove, .init(moveId: "m-1", callId: "c1"))
        return model
    }

    @MainActor func testPollSeesFailedAndClears() async {
        let backend = FakeBackend()
        backend.statuses = [.success(.init(status: .ringing, detail: nil)),
                            .success(.init(status: .failed, detail: "no answer"))]
        let clock = FakeClock(), store = PendingMoveStore()
        let model = await movingHere(backend, clock, store)
        await clock.advance(by: 2)
        XCTAssertNotNil(model.pendingMove, "ringing is not an outcome")
        XCTAssertNil(model.errorMessage)
        await clock.advance(by: 2)
        XCTAssertNil(model.pendingMove)
        XCTAssertEqual(model.errorMessage, Self.failedText)
        XCTAssertEqual(backend.polls, 2)
        XCTAssertNil(store.consume(moveId: "m-1"), "a late INVITE for it must ring, not auto-answer")
        let polls = backend.polls
        await clock.advance(by: 40)
        XCTAssertEqual(backend.polls, polls, "polling stopped")
    }

    @MainActor func testPollSeesMovedAndClearsQuietly() async {
        let backend = FakeBackend()
        backend.statuses = [.success(.init(status: .moved, detail: nil))]
        let clock = FakeClock()
        let model = await movingHere(backend, clock, PendingMoveStore())
        await clock.advance(by: 2)
        XCTAssertNil(model.pendingMove)
        XCTAssertNil(model.errorMessage)
        await clock.advance(by: 40)
        XCTAssertNil(model.errorMessage, "the timeout was cancelled with the move")
        XCTAssertEqual(backend.polls, 1)
    }

    @MainActor func testWebSocketFailureClearsAndStopsPolling() async {
        let backend = FakeBackend()
        let clock = FakeClock()
        let model = await movingHere(backend, clock, PendingMoveStore())
        await clock.advance(by: 2)
        model.handle(.moveFailed(callId: "c1", moveId: "m-1", detail: "refused"))
        XCTAssertNil(model.pendingMove)
        XCTAssertEqual(model.errorMessage, Self.failedText)
        let polls = backend.polls
        await clock.advance(by: 40)
        XCTAssertEqual(backend.polls, polls)
    }

    @MainActor func testWebSocketFailureOfAnotherMoveIsIgnored() async {
        let clock = FakeClock()
        let model = await movingHere(FakeBackend(), clock, PendingMoveStore())
        model.handle(.moveFailed(callId: "c9", moveId: "m-9", detail: nil))
        XCTAssertNotNil(model.pendingMove)
        XCTAssertNil(model.errorMessage)
    }

    @MainActor func testCallEndedEndsThePendingMoveWithoutAMessage() async {
        let clock = FakeClock(), store = PendingMoveStore()
        let model = await movingHere(FakeBackend(), clock, store)
        model.handle(.ended(callId: "c1"))
        XCTAssertNil(model.pendingMove)
        XCTAssertNil(model.errorMessage)
        XCTAssertNil(store.consume(moveId: "m-1"))
    }

    @MainActor func testTimeoutAfter30SecondsEvenWhenPollsFail() async {
        let backend = FakeBackend()
        backend.statuses = [.failure(PbxApiClient.ApiError.httpError(statusCode: 500, message: "boom"))]
        let clock = FakeClock()
        let model = await movingHere(backend, clock, PendingMoveStore())
        await clock.advance(by: 29)
        XCTAssertNotNil(model.pendingMove)
        XCTAssertNil(model.errorMessage)
        XCTAssertGreaterThan(backend.polls, 5, "kept polling through the errors")
        await clock.advance(by: 1)
        XCTAssertNil(model.pendingMove)
        XCTAssertEqual(model.errorMessage, Self.failedText)
        let polls = backend.polls
        await clock.advance(by: 20)
        XCTAssertEqual(backend.polls, polls)
    }

    @MainActor func testMoveToTracksTheMoveToo() async {
        let backend = FakeBackend()
        backend.calls = [call(id: "c1", reg: "r-me", sip: nil)]
        backend.statuses = [.success(.init(status: .failed, detail: nil))]
        let clock = FakeClock()
        let model = model(backend, store: PendingMoveStore(), clock: clock)
        let target = UserDevice(registrationId: "r-desk", label: "Desk", userAgent: nil, transport: nil, online: true)
        let ok = await model.moveOwnCall(to: target)
        XCTAssertTrue(ok)
        XCTAssertEqual(model.pendingMove?.callId, "c1")
        await clock.advance(by: 2)
        XCTAssertNil(model.pendingMove)
        XCTAssertEqual(model.errorMessage, Self.failedText)
        XCTAssertNil(model.takeMovedAway(), "the call never left, so no 'Moved to' notice")
    }

    @MainActor func testPostErrorsStartNoPendingMove() async {
        let backend = FakeBackend()
        backend.moveResult = .failure(PbxApiClient.ApiError.httpError(statusCode: 422, message: "x"))
        let model = model(backend, store: PendingMoveStore(), clock: FakeClock())
        await model.moveHere(call(id: "c1"))
        XCTAssertNil(model.pendingMove)
        XCTAssertEqual(model.errorMessage, "That device is offline")
    }

    func testPostErrorMapping() {
        func text(_ code: Int) -> String {
            CallMoveModel.describe(PbxApiClient.ApiError.httpError(statusCode: code, message: ""))
        }
        XCTAssertEqual(text(422), "That device is offline")
        XCTAssertEqual(text(409), "The call can't be moved right now")
        XCTAssertEqual(text(404), "That call has ended")
    }

    func testParsesMoveFailedAndStatus() throws {
        XCTAssertEqual(
            CallMoveEvent.parse(#"{"type":"call_move_failed","call_id":"c1","move_id":"m-1","detail":"declined"}"#),
            .moveFailed(callId: "c1", moveId: "m-1", detail: "declined"))
        let status = try PbxApiClient.jsonDecoder.decode(MoveStatus.self, from: Data(#"{"status":"failed","detail":"no answer"}"#.utf8))
        XCTAssertEqual(status, MoveStatus(status: .failed, detail: "no answer"))
    }

    func testMoveStatusRequestPath() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.respond(200, #"{"status":"ringing"}"#)
        let client = PbxApiClient(baseUrl: "https://api.example.com", session: StubURLProtocol.session())
        let status = try await client.moveStatus(jwt: "jwt", moveId: "m-1")
        XCTAssertEqual(status.status, .ringing)
        let sent = try XCTUnwrap(StubURLProtocol.requests.first)
        XCTAssertEqual(sent.method, "GET")
        XCTAssertEqual(sent.url.path, "/api/v1/me/moves/m-1")
    }

    @MainActor func testStaleFailureForAnotherMoveOnTheSameCallIsIgnored() async {
        let model = await movingHere(FakeBackend(), FakeClock(), PendingMoveStore())
        model.handle(.moveFailed(callId: "c1", moveId: "m-0", detail: nil))
        XCTAssertNotNil(model.pendingMove)
        XCTAssertNil(model.errorMessage)
        model.handle(.moveFailed(callId: "c1", moveId: nil, detail: nil))
        XCTAssertNil(model.pendingMove, "without a move id the call id decides")
    }

    @MainActor func testASecondMoveWaitsForThePendingOne() async {
        let backend = FakeBackend()
        let model = await movingHere(backend, FakeClock(), PendingMoveStore())
        XCTAssertTrue(model.isBusy)
        backend.moveResult = .success("m-2")
        await model.moveHere(call(id: "c1"))
        XCTAssertEqual(model.pendingMove?.moveId, "m-1")
        XCTAssertEqual(backend.moved.count, 1)
        let target = UserDevice(registrationId: "r-x", label: nil, userAgent: nil, transport: nil, online: true)
        let ok = await model.moveOwnCall(to: target)
        XCTAssertFalse(ok)
        XCTAssertEqual(backend.moved.count, 1)
    }

    @MainActor func testReplacingAMoveDiscardsTheOldStoreEntry() async {
        let store = PendingMoveStore()
        let model = await movingHere(FakeBackend(), FakeClock(), store)
        model.registerMove(moveId: "m-2", callId: "c1")
        XCTAssertEqual(model.pendingMove?.moveId, "m-2")
        XCTAssertNil(store.consume(moveId: "m-1"))
        XCTAssertNotNil(store.consume(moveId: "m-2"))
    }

    @MainActor func testTimeoutStillCountsAMoveThatFinishedMeanwhile() async {
        let backend = FakeBackend()
        let clock = FakeClock()
        let model = await movingHere(backend, clock, PendingMoveStore())
        await clock.advance(by: 29)
        XCTAssertNotNil(model.pendingMove)
        backend.statuses = [.success(.init(status: .moved, detail: nil))]
        await clock.advance(by: 1)
        XCTAssertNil(model.pendingMove)
        XCTAssertNil(model.errorMessage)
    }

    @MainActor func testTimeoutFinalLookErrorIsAFailure() async {
        let backend = FakeBackend()
        backend.statuses = [.failure(PbxApiClient.ApiError.httpError(statusCode: 500, message: ""))]
        let clock = FakeClock()
        let model = await movingHere(backend, clock, PendingMoveStore())
        await clock.advance(by: 30)
        XCTAssertEqual(model.errorMessage, Self.failedText)
    }

    @MainActor func testAutoMoveFromTheTriggerIsTrackedAndTimesOut() async {
        let clock = FakeClock()
        let model = model(FakeBackend(), store: PendingMoveStore(), clock: clock)
        model.registerMove(moveId: "m-7", callId: "c1")
        XCTAssertEqual(model.pendingMove, .init(moveId: "m-7", callId: "c1"))
        await clock.advance(by: 30)
        XCTAssertNil(model.pendingMove)
        XCTAssertEqual(model.errorMessage, Self.failedText)
    }
}

// MARK: - Move here by pull

extension CallMoveTests {
    /// Answers each pull with the next result, recording what "Move here"
    /// showed while it pulled.
    @MainActor private final class FakePuller: CallPuller {
        var results: [PullAttempt]
        var pulled: [String] = []
        var movingHereDuringPull: [Bool] = []
        weak var model: CallMoveModel?

        init(_ results: [PullAttempt]) { self.results = results }

        func pull(_ call: UserCall) async -> PullAttempt {
            pulled.append(call.id)
            movingHereDuringPull.append(model?.isMovingHere(call) ?? false)
            return results.isEmpty ? .failed : results.removeFirst()
        }
    }

    @MainActor private func pulling(
        _ backend: FakeBackend, _ puller: FakePuller, clock: FakeClock? = nil
    ) -> CallMoveModel {
        let clock = clock ?? FakeClock()
        let model = CallMoveModel(backend: backend, pending: PendingMoveStore(), puller: puller,
                                  sleeper: { try await clock.sleep($0) })
        model.hasLocalCall = { false }
        model.deviceId = { "6f1c2a9e-1111-4222-8333-944455556666" }
        model.isSignedIn = { true }
        puller.model = model
        return model
    }

    func testPullAttemptsFromTheCoresRefusals() {
        XCTAssertEqual(PullAttempt.from(MobileError.NothingToPull(message: "404")), .nothingToPull)
        XCTAssertEqual(PullAttempt.from(MobileError.PullBusy(message: "491")), .busy)
        XCTAssertEqual(PullAttempt.from(MobileError.Cancelled(message: "hung up")), .cancelled)
        XCTAssertEqual(PullAttempt.from(MobileError.CallFailed(message: "403")), .failed)
        XCTAssertEqual(PullAttempt.from(MobileError.InvalidState(message: "bad id")), .failed)
        XCTAssertEqual(PullAttempt.from(SipError.notConfigured), .failed)
    }

    func testPullRules() {
        XCTAssertEqual(CallPullRules.next(after: .connected, attempt: 1), .done)
        XCTAssertEqual(CallPullRules.next(after: .nothingToPull, attempt: 1), .fallBackToMove)
        XCTAssertEqual(CallPullRules.next(after: .busy, attempt: 1), .retry(after: 1))
        XCTAssertEqual(CallPullRules.next(after: .busy, attempt: 2),
                       .fail("The call is being moved or transferred. Try again in a moment."))
        XCTAssertEqual(CallPullRules.next(after: .failed, attempt: 1), .fail("The call could not be moved."))
        XCTAssertEqual(CallPullRules.next(after: .cancelled, attempt: 1), .stop)
    }

    @MainActor func testMoveHerePullsAndNeedsNoApiMove() async {
        let backend = FakeBackend()
        let puller = FakePuller([.connected])
        let model = pulling(backend, puller)
        let target = call(id: "c1")
        await model.moveHere(target)
        XCTAssertEqual(puller.pulled, ["c1"])
        XCTAssertEqual(puller.movingHereDuringPull, [true], "\"Moving call here…\" while it pulls")
        XCTAssertTrue(backend.moved.isEmpty)
        XCTAssertNil(model.pendingMove)
        XCTAssertNil(model.errorMessage)
        XCTAssertNil(model.notice, "the core chirps when the call lands; the app adds nothing")
        XCTAssertFalse(model.isMovingHere(target))
        XCTAssertFalse(model.isBusy)
    }

    @MainActor func testNothingToPullFallsBackToTheApiMoveAndKeepsShowingProgress() async {
        let backend = FakeBackend()
        backend.calls = [call(id: "c1")]
        let puller = FakePuller([.nothingToPull])
        let model = pulling(backend, puller)
        let target = call(id: "c1")
        await model.moveHere(target)
        XCTAssertEqual(puller.pulled, ["c1"])
        XCTAssertEqual(backend.moved.first?.0, "c1")
        XCTAssertEqual(backend.moved.first?.1, "r-me", "moved to this phone's registration")
        XCTAssertEqual(model.pendingMove, .init(moveId: "m-1", callId: "c1"))
        XCTAssertTrue(model.isMovingHere(target), "progress stays until the move's INVITE arrives")
        XCTAssertNil(model.errorMessage)
    }

    @MainActor func testNothingToPullForACallNoLongerListedSaysItEnded() async {
        let backend = FakeBackend()
        backend.calls = []
        let model = pulling(backend, FakePuller([.nothingToPull]))
        await model.moveHere(call(id: "c1"))
        XCTAssertTrue(backend.moved.isEmpty)
        XCTAssertEqual(model.errorMessage, "That call has ended")
    }

    @MainActor func testBusyIsPulledOnceMoreAfterASecond() async {
        let backend = FakeBackend()
        let clock = FakeClock()
        let puller = FakePuller([.busy, .connected])
        let model = pulling(backend, puller, clock: clock)
        let moving = Task { await model.moveHere(call(id: "c1")) }
        await clock.settle()
        XCTAssertEqual(puller.pulled.count, 1)
        XCTAssertTrue(model.isMovingHere(call(id: "c1")), "progress through the wait")
        await clock.advance(by: 1)
        await moving.value
        XCTAssertEqual(puller.pulled, ["c1", "c1"])
        XCTAssertNil(model.errorMessage)
        XCTAssertTrue(backend.moved.isEmpty)
    }

    @MainActor func testBusyTwiceIsExplained() async {
        let backend = FakeBackend()
        let clock = FakeClock()
        let puller = FakePuller([.busy, .busy])
        let model = pulling(backend, puller, clock: clock)
        let moving = Task { await model.moveHere(call(id: "c1")) }
        await clock.advance(by: 1)
        await moving.value
        XCTAssertEqual(puller.pulled.count, 2, "retried once, not more")
        XCTAssertEqual(model.errorMessage, "The call is being moved or transferred. Try again in a moment.")
        XCTAssertTrue(backend.moved.isEmpty)
        XCTAssertFalse(model.isBusy)
    }

    @MainActor func testOtherPullErrorsAreShown() async {
        let backend = FakeBackend()
        let model = pulling(backend, FakePuller([.failed]))
        await model.moveHere(call(id: "c1"))
        XCTAssertEqual(model.errorMessage, "The call could not be moved.")
        XCTAssertTrue(backend.moved.isEmpty)
    }

    @MainActor func testAPullTheUserHungUpEndsQuietly() async {
        let backend = FakeBackend()
        let model = pulling(backend, FakePuller([.cancelled]))
        await model.moveHere(call(id: "c1"))
        XCTAssertNil(model.errorMessage)
        XCTAssertTrue(backend.moved.isEmpty)
    }

    @MainActor func testWithoutAPullerMoveHereUsesTheApi() async {
        let backend = FakeBackend()
        let model = model(backend, store: PendingMoveStore())
        await model.moveHere(call(id: "c1"))
        XCTAssertEqual(backend.moved.first?.0, "c1")
    }

    // MARK: Pulled call

    func testAPulledCallShowsItsPartyNotStarEleven() {
        let pbx = call(id: "c1", started: 500)
        let pulled = CallManager.pullCall(for: pbx, uuid: UUID(), engineCallId: "outgoing-abc")
        XCTAssertEqual(pulled.remoteUri, "+13035550100")
        XCTAssertEqual(pulled.remoteName, "Ada")
        XCTAssertEqual(pulled.displayName, "Ada")
        XCTAssertEqual(pulled.pullCallId, "c1")
        XCTAssertEqual(pulled.engineCallId, "outgoing-abc")
        XCTAssertEqual(pulled.direction, .outbound)
        XCTAssertEqual(pulled.originalStartedAt, Date(timeIntervalSince1970: 500), "counts from the start on the other device")
        XCTAssertEqual(pulled.connectingStatus, "Moving call here…")

        let nameless = UserCall(id: "c2", state: "active", direction: "inbound",
                                remote: .init(number: nil, name: "Front desk"), startedAt: Date(),
                                device: .init(registrationId: "r", label: nil, userAgent: nil, transport: nil),
                                sipCallId: nil)
        XCTAssertEqual(CallManager.pullCall(for: nameless, uuid: UUID(), engineCallId: "outgoing-x").remoteUri, "Front desk")
    }

    func testARefusedPullIsNeitherHistoryNorAFailedCall() {
        var pulled = CallManager.pullCall(for: call(id: "c1"), uuid: UUID(), engineCallId: "outgoing-abc")
        XCTAssertFalse(CallManager.recordsHistory(pulled))
        let ending = CallEnding.resolve(for: pulled, reason: .failed)
        XCTAssertEqual(ending.callKitReason, .remoteEnded, "not reported to CallKit as a failed call")
        XCTAssertFalse(CallEnding.isDropped(pulled, reason: .failed))

        pulled.callId = "outgoing-abc"
        pulled.connectedAt = Date()
        XCTAssertTrue(CallManager.recordsHistory(pulled), "a pulled call that connected is history")
        let record = CallRecord(call: pulled, outcome: .answered)
        XCTAssertEqual(record.remoteUri, "+13035550100", "history names the party, not *11")
        XCTAssertEqual(record.remoteName, "Ada")
    }

    // MARK: Moved end

    @MainActor func testMovedEndWithAnUnknownDeviceSaysAnotherDevice() {
        let model = model(FakeBackend(), store: PendingMoveStore())
        XCTAssertTrue(model.callEnded(reason: .moved, wasConnected: true))
        XCTAssertEqual(model.notice?.message, "Moved to another device")
        XCTAssertNotEqual(model.notice?.message, "Call ended")
    }

    @MainActor func testMovedEndNamesTheDeviceThisPhoneSentItTo() async {
        let backend = FakeBackend()
        backend.calls = [call(id: "mine", reg: "r-me", sip: nil)]
        let model = model(backend, store: PendingMoveStore())
        let tablet = UserDevice(registrationId: "r-tab", label: "iPad", userAgent: nil, transport: nil, online: true)
        _ = await model.moveOwnCall(to: tablet)
        XCTAssertTrue(model.callEnded(reason: .moved, wasConnected: true))
        XCTAssertEqual(model.notice?.message, "Moved to iPad")
    }

    @MainActor func testMovedEndNamesTheDeviceFromTheMovedEvent() async {
        let backend = FakeBackend()
        let tablet = UserDevice(registrationId: "r-tab", label: "iPad", userAgent: nil, transport: nil, online: true)
        backend.all = [tablet]
        let model = model(backend, store: PendingMoveStore())
        await model.loadDevices()
        model.handle(.moved(callId: "c1", from: "r-me", to: "r-tab"))
        XCTAssertTrue(model.callEnded(reason: .moved, wasConnected: true))
        XCTAssertEqual(model.notice?.message, "Moved to iPad")
    }

    @MainActor func testALaterMovedEventNamesTheDevice() async {
        let backend = FakeBackend()
        backend.all = [UserDevice(registrationId: "r-tab", label: "iPad", userAgent: nil, transport: nil, online: true)]
        let model = model(backend, store: PendingMoveStore())
        _ = await model.ownRegistration()
        XCTAssertTrue(model.callEnded(reason: .moved, wasConnected: true))
        XCTAssertEqual(model.notice?.message, "Moved to another device")
        model.handle(.moved(callId: "c1", from: "r-me", to: "r-tab"))
        for _ in 0..<30 { await Task.yield() }
        XCTAssertEqual(model.notice?.message, "Moved to iPad")
    }

    @MainActor func testOlderGatewaysRemoteHangupAfterAMoveIsStillAMove() async {
        let backend = FakeBackend()
        backend.calls = [call(id: "mine", reg: "r-me", sip: nil)]
        let model = model(backend, store: PendingMoveStore())
        XCTAssertFalse(model.callEnded(reason: .remoteHangup, wasConnected: true), "a plain hangup is not a move")
        XCTAssertNil(model.notice)
        _ = await model.moveOwnCall(to: UserDevice(registrationId: "r-tab", label: "iPad", userAgent: nil, transport: nil, online: true))
        XCTAssertTrue(model.callEnded(reason: .remoteHangup, wasConnected: true))
        XCTAssertEqual(model.notice?.message, "Moved to iPad")
    }

    func testMovedIsRecordedAsMovedOnNotFailed() {
        var call = ActiveCall(uuid: UUID(), callToken: nil, remoteUri: "1002", remoteName: nil,
                              direction: .outbound, state: .connected)
        call.connectedAt = Date()
        let ending = CallEnding.resolve(for: call, reason: .moved)
        XCTAssertEqual(ending.outcome, .transferred)
        XCTAssertEqual(ending.callKitReason, .remoteEnded)
        XCTAssertFalse(CallEnding.isDropped(call, reason: .moved))
    }

    // MARK: Cues

    /// The core plays the handoff chirp before a moved call's `Ended` and
    /// when a pulled call's audio lands. The app neither plays a sound of
    /// its own nor cuts the core's short: the moved end is reported to
    /// CallKit (which ends the audio session) only on `Ended`, after the
    /// chirp, and a pull's success changes nothing but the banner.
    @MainActor func testMovedEndAndPullSuccessLeaveTheCueToTheCore() async {
        var connected = ActiveCall(uuid: UUID(), callToken: nil, remoteUri: "1002", remoteName: nil,
                                   direction: .outbound, state: .connected)
        connected.connectedAt = Date()
        XCTAssertNotNil(CallEnding.resolve(for: connected, reason: .moved).callKitReason,
                        "ended in CallKit on the core's Ended, once, after its chirp")

        let backend = FakeBackend()
        let puller = FakePuller([.connected])
        let model = pulling(backend, puller)
        await model.moveHere(call(id: "c1"))
        XCTAssertEqual(puller.pulled.count, 1, "one pull, so one chirp")
        XCTAssertNil(model.notice)
        XCTAssertNil(model.errorMessage)
        XCTAssertTrue(model.callEnded(reason: .moved, wasConnected: true))
        XCTAssertNil(model.errorMessage)
    }

    // MARK: Reconnecting

    func testReconnectingFollowsTheCore() {
        var registry = CallRegistry()
        var call = ActiveCall(uuid: UUID(), callToken: nil, remoteUri: "1002", remoteName: nil,
                              direction: .outbound, state: .connected)
        call.callId = "outgoing-1"
        call.connectedAt = Date()
        registry.add(call)
        XCTAssertFalse(registry[call.uuid]?.isRecovering ?? true)
        registry.setRecovering(engineCallId: "outgoing-1", true)
        XCTAssertEqual(registry[call.uuid]?.isRecovering, true)
        registry.setRecovering(engineCallId: "other", false)
        XCTAssertEqual(registry[call.uuid]?.isRecovering, true, "another call's report changes nothing")
        registry.setRecovering(engineCallId: "outgoing-1", false)
        XCTAssertEqual(registry[call.uuid]?.isRecovering, false)

        registry.setRecovering(engineCallId: "outgoing-1", true)
        registry.modify(uuid: call.uuid) { $0.setHeld(true) }
        XCTAssertEqual(registry[call.uuid]?.isRecovering, false, "holding a call ends recovering")
    }

    // MARK: No media

    /// The PBX ends a moved or pulled call here with `no_media` when no
    /// audio arrived from this phone: the call stayed on the old device.
    @MainActor func testNoMediaSaysTheCallStayedOnTheOldDevice() {
        let model = model(FakeBackend(), store: PendingMoveStore())
        model.showStayed(on: "Desk phone")
        XCTAssertEqual(model.notice?.message, "The call stayed on Desk phone: audio didn't connect here")
        XCTAssertNotEqual(model.notice?.message, "Call ended")
        model.showStayed(on: nil)
        XCTAssertEqual(model.notice?.message, "The call stayed on the other device: audio didn't connect here")
        model.showStayed(on: "")
        XCTAssertEqual(model.notice?.message, "The call stayed on the other device: audio didn't connect here")
    }

    @MainActor func testAMovedEventDoesNotRenameAStayedNotice() async {
        let backend = FakeBackend()
        backend.all = [UserDevice(registrationId: "r-tab", label: "iPad", userAgent: nil, transport: nil, online: true)]
        let model = model(backend, store: PendingMoveStore())
        _ = await model.ownRegistration()
        model.showStayed(on: nil)
        model.handle(.moved(callId: "c1", from: "r-me", to: "r-tab"))
        for _ in 0..<30 { await Task.yield() }
        XCTAssertEqual(model.notice?.message, "The call stayed on the other device: audio didn't connect here")
    }

    func testANoMediaEndIsNeitherHistoryNorAFailedCall() {
        var pulled = CallManager.pullCall(for: call(id: "c1"), uuid: UUID(), engineCallId: "outgoing-abc")
        XCTAssertEqual(pulled.movedFromLabel, "Desk phone", "a pull knows the device it came from")
        pulled.callId = "outgoing-abc"
        pulled.connectedAt = Date()
        let ending = CallEnding.resolve(for: pulled, reason: .noMedia)
        XCTAssertEqual(ending.callKitReason, .remoteEnded, "not reported to CallKit as a failed call")
        XCTAssertFalse(CallEnding.isDropped(pulled, reason: .noMedia))
        pulled.stayedOnOtherDevice = true
        XCTAssertFalse(CallManager.recordsHistory(pulled), "the call went on on the other device")
    }
}

/// A call the PBX rings back to the user after a move failed
/// (`X-Aria-Returning`): labeled from the push, or from the offer when the
/// push did not say.
final class ReturningCallTests: XCTestCase {
    private func parse(_ payload: [AnyHashable: Any]) throws -> IncomingPush {
        try IncomingPush.parse(payload, configuredGateway: "https://gw.example.com").get()
    }

    func testThePushSaysWhetherTheCallIsComingBack() throws {
        XCTAssertTrue(try parse(["callToken": "t", "returning": "move"]).returning)
        XCTAssertTrue(try parse(["callToken": "t", "returning": "park"]).returning, "any value counts")
        XCTAssertFalse(try parse(["callToken": "t", "returning": ""]).returning)
        XCTAssertFalse(try parse(["callToken": "t"]).returning)
    }

    func testACallComingBackNeverPlaysRingback() {
        var call = ActiveCall(uuid: UUID(), callToken: "tok-rt-rb", remoteUri: "+15550001111", remoteName: "Ann Lee",
                              direction: .inbound, state: .incoming)
        call.isReturning = true
        XCTAssertFalse(RingbackPolicy.shouldPlay([call]))
        call.state = .connecting
        XCTAssertFalse(RingbackPolicy.shouldPlay([call]), "answering it is not dialing")
    }

    func testRepeatedRingsBackPostOneMissedNoticePerParty() {
        let gate = ReturningCallLabel.MissedNoticeGate(window: 600)
        let start = Date()
        XCTAssertTrue(gate.claim(remoteUri: "911", now: start))
        XCTAssertFalse(gate.claim(remoteUri: "911", now: start.addingTimeInterval(30)), "the next round")
        XCTAssertFalse(gate.claim(remoteUri: "911", now: start.addingTimeInterval(590)), "still the same call")
        XCTAssertTrue(gate.claim(remoteUri: "+15550001111", now: start.addingTimeInterval(30)), "another party")
        XCTAssertTrue(gate.claim(remoteUri: "911", now: start.addingTimeInterval(1200)), "after the window")
    }

    @MainActor
    func testAPushThatIsAlsoAHoldReturnOrMoveKeepsThatLabel() {
        let manager = CallManager.shared
        var updates: [CXCallUpdate] = []
        manager.onIncomingReport = { updates.append($0) }
        defer {
            manager.onIncomingReport = nil
            manager.loadFixture(calls: [])
        }
        manager.reportPushIncomingCall(
            uuid: UUID(), callToken: "tok-rt-9", callerUri: "+15550001111", callerName: "Ann Lee",
            holdReturnId: "hw-1", holdReturnName: "Acme Bank", returning: true
        ) { _ in }
        XCTAssertEqual(updates.last?.localizedCallerName, "They're back — Acme Bank")
        XCTAssertEqual(manager.registry.call(callToken: "tok-rt-9")?.isReturning, false)
        manager.loadFixture(calls: [])
        manager.reportPushIncomingCall(
            uuid: UUID(), callToken: "tok-rt-10", callerUri: "+15550001111", callerName: "Ann Lee",
            moveId: "m-unknown", moveFrom: "Desk", returning: true
        ) { _ in }
        XCTAssertEqual(updates.last?.localizedCallerName, "Ann Lee · Moving call from Desk")
        XCTAssertEqual(manager.registry.call(callToken: "tok-rt-10")?.isReturning, false)
    }

    func testTheLabels() {
        XCTAssertEqual(ReturningCallLabel.status, "Your call is coming back")
        XCTAssertEqual(ReturningCallLabel.callKitName(name: "Ann Lee"), "Ann Lee · Your call is coming back")
    }

    private func offer(_ token: String, returning: CallReturning?) -> CallOffer {
        CallOffer(callToken: token, callerUri: "+15550001111", callerName: "Ann Lee", sdpOffer: "",
                  moveId: nil, holdReturnId: nil, holdReturnName: nil, originate: nil, returning: returning)
    }

    @MainActor
    func testThePushLabelsTheRingWithTheFarParty() {
        let manager = CallManager.shared
        var updates: [CXCallUpdate] = []
        manager.onIncomingReport = { updates.append($0) }
        defer {
            manager.onIncomingReport = nil
            manager.loadFixture(calls: [])
        }
        manager.reportPushIncomingCall(
            uuid: UUID(), callToken: "tok-rt-1", callerUri: "+15550001111", callerName: "Ann Lee",
            returning: true
        ) { _ in }
        XCTAssertEqual(updates.map(\.localizedCallerName), ["Ann Lee · Your call is coming back"])
        XCTAssertEqual(updates.first?.remoteHandle?.value, "+15550001111")
        let call = manager.registry.call(callToken: "tok-rt-1")
        XCTAssertEqual(call?.isReturning, true)
        XCTAssertEqual(call?.remoteName, "Ann Lee", "the app's own screen names the far party")
        XCTAssertEqual(call?.direction, .inbound)

        manager.loadFixture(calls: [])
        updates = []
        manager.reportPushIncomingCall(
            uuid: UUID(), callToken: "tok-rt-2", callerUri: "sip-unknown-rt", callerName: nil,
            returning: true
        ) { _ in }
        XCTAssertEqual(updates.map(\.localizedCallerName), ["sip-unknown-rt · Your call is coming back"])
    }

    @MainActor
    func testAnOrdinaryPushIsNotLabeled() {
        let manager = CallManager.shared
        var updates: [CXCallUpdate] = []
        manager.onIncomingReport = { updates.append($0) }
        defer {
            manager.onIncomingReport = nil
            manager.loadFixture(calls: [])
        }
        manager.reportPushIncomingCall(
            uuid: UUID(), callToken: "tok-rt-3", callerUri: "+15550001111", callerName: "Ann Lee"
        ) { _ in }
        XCTAssertEqual(updates.map(\.localizedCallerName), ["Ann Lee"])
        XCTAssertEqual(manager.registry.call(callToken: "tok-rt-3")?.isReturning, false)
    }

    @MainActor
    func testTheOfferRelabelsARingThePushDidNotLabel() {
        let manager = CallManager.shared
        var updates: [CXCallUpdate] = []
        manager.onIncomingReport = { updates.append($0) }
        defer {
            manager.onIncomingReport = nil
            manager.loadFixture(calls: [])
        }
        let call = ActiveCall(uuid: UUID(), callToken: "tok-rt-4", remoteUri: "+15550001111", remoteName: "Ann Lee",
                              direction: .inbound, state: .incoming)
        manager.loadFixture(calls: [call])
        manager.offerReceived(offer("tok-rt-4", returning: .move))
        XCTAssertEqual(manager.registry.call(callToken: "tok-rt-4")?.isReturning, true)
        XCTAssertEqual(manager.registry.call(callToken: "tok-rt-4")?.remoteName, "Ann Lee", "only CallKit is relabeled")
        XCTAssertEqual(updates.map(\.localizedCallerName), ["Ann Lee · Your call is coming back"])

        // Once is enough: a second offer (or one for a labeled call) does not
        // update CallKit again.
        manager.offerReceived(offer("tok-rt-4", returning: .move))
        XCTAssertEqual(updates.count, 1)
    }

    @MainActor
    func testTheOfferLeavesOrdinaryAndAnsweredCallsAlone() {
        let manager = CallManager.shared
        var updates: [CXCallUpdate] = []
        manager.onIncomingReport = { updates.append($0) }
        defer {
            manager.onIncomingReport = nil
            manager.loadFixture(calls: [])
        }
        let ringing = ActiveCall(uuid: UUID(), callToken: "tok-rt-5", remoteUri: "+15550001111", remoteName: "Ann Lee",
                                 direction: .inbound, state: .incoming)
        var holdReturn = ActiveCall(uuid: UUID(), callToken: "tok-rt-6", remoteUri: "+15550002222", remoteName: "Acme",
                                    direction: .inbound, state: .incoming)
        holdReturn.holdReturnId = "hw-1"
        manager.loadFixture(calls: [ringing, holdReturn])
        manager.offerReceived(offer("tok-rt-5", returning: nil))
        manager.offerReceived(offer("tok-rt-6", returning: .move))
        XCTAssertEqual(manager.registry.call(callToken: "tok-rt-5")?.isReturning, false)
        XCTAssertEqual(manager.registry.call(callToken: "tok-rt-6")?.isReturning, false, "They're back keeps its line")
        XCTAssertTrue(updates.isEmpty)

        // An offer that is also a hold return, or a move, leaves the line to them.
        let plain = ActiveCall(uuid: UUID(), callToken: "tok-rt-7", remoteUri: "+15550003333", remoteName: "Bo",
                               direction: .inbound, state: .incoming)
        let unrequestedMove = ActiveCall(uuid: UUID(), callToken: "tok-rt-8", remoteUri: "+15550004444",
                                         remoteName: "Cy · Moving call from Desk", direction: .inbound, state: .incoming)
        manager.loadFixture(calls: [plain, unrequestedMove])
        manager.offerReceived(CallOffer(
            callToken: "tok-rt-7", callerUri: "+15550003333", callerName: "Bo", sdpOffer: "",
            moveId: nil, holdReturnId: "hw-2", holdReturnName: nil, originate: nil, returning: .move))
        manager.offerReceived(CallOffer(
            callToken: "tok-rt-8", callerUri: "+15550004444", callerName: "Cy", sdpOffer: "",
            moveId: "m-1", holdReturnId: nil, holdReturnName: nil, originate: nil, returning: .move))
        XCTAssertEqual(manager.registry.call(callToken: "tok-rt-7")?.isReturning, false)
        XCTAssertEqual(manager.registry.call(callToken: "tok-rt-8")?.isReturning, false)
        XCTAssertTrue(updates.isEmpty)

        var answered = ringing
        answered.state = .connected
        XCTAssertFalse(ReturningCallLabel.needsRelabel(answered))
    }
}
