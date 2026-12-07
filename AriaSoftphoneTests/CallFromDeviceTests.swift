import AriaKit
import XCTest
@testable import AriaSoftphone

/// "Call from another device" and the push that rings this phone for it.
final class CallFromDeviceTests: XCTestCase {
    private let gateway = "https://push.example.com"

    private func device(_ id: String, online: Bool = true, canPlace: Bool = true) -> UserDevice {
        UserDevice(registrationId: id, label: id, userAgent: nil, transport: nil, online: online, canPlaceCalls: canPlace)
    }

    // MARK: Wire

    func testDevicesReadCanPlaceCalls() throws {
        let json = """
        [{"registration_id":"a","label":"Desk","online":true,"can_place_calls":true},
         {"registration_id":"b","label":"Old","online":true}]
        """
        let devices = try PbxApiClient.jsonDecoder.decode([UserDevice].self, from: Data(json.utf8))
        XCTAssertEqual(devices.map(\.canPlaceCalls), [true, false])
    }

    func testPlaceCallPostsAndReturnsTheCallId() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.respond(201, #"{"call_id":"c-1"}"#)
        let client = PbxApiClient(baseUrl: "https://api.example.com", session: StubURLProtocol.session())
        let id = try await client.placeCall(jwt: "jwt", destination: "+14155550142", deviceId: "r-desk")
        XCTAssertEqual(id, "c-1")
        let sent = try XCTUnwrap(StubURLProtocol.requests.first)
        XCTAssertEqual(sent.method, "POST")
        XCTAssertEqual(sent.url.path, "/api/v1/me/calls")
        XCTAssertEqual(sent.body?["destination"] as? String, "+14155550142")
        XCTAssertEqual(sent.body?["device_id"] as? String, "r-desk")
    }

    func testPlaceCallWithoutACallIdFails() async {
        StubURLProtocol.reset()
        StubURLProtocol.respond(201, "{}")
        let client = PbxApiClient(baseUrl: "https://api.example.com", session: StubURLProtocol.session())
        do {
            _ = try await client.placeCall(jwt: "jwt", destination: "1", deviceId: "d")
            XCTFail("expected a failure")
        } catch {}
    }

    func testStatusIsReadFromTheTenantsCallRoute() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.respond(200, #"{"status":"ringing"}"#)
        let client = PbxApiClient(baseUrl: "https://api.example.com", session: StubURLProtocol.session())
        let status = try await client.originatedCallStatus(jwt: "jwt", tenantId: "t-1", callId: "c-1")
        XCTAssertEqual(status.status, .ringing)
        XCTAssertEqual(StubURLProtocol.requests.first?.url.path, "/api/v1/tenants/t-1/calls/c-1")
    }

    func testEveryStatusParses() throws {
        for name in ["pending", "ringing", "connected", "failed", "expired"] {
            let status = try PbxApiClient.OriginatedCallStatus.parse(Data(#"{"status":"\#(name)"}"#.utf8))
            XCTAssertEqual(status.status.rawValue, name)
        }
    }

    func testAFullClickCallResponseParsesWithItsDetail() throws {
        let body = #"""
        {"id":"c-1","extension_id":"e-1","destination":"+14155550142","status":"failed","detail":"Device declined","created_at":"2026-12-03T10:00:00Z","updated_at":"2026-12-03T10:00:05Z"}
        """#
        let status = try PbxApiClient.OriginatedCallStatus.parse(Data(body.utf8))
        XCTAssertEqual(status.status, .failed)
        XCTAssertEqual(status.detail, "Device declined")
        let pending = try PbxApiClient.OriginatedCallStatus.parse(Data(#"{"id":"c-1","status":"pending","detail":null}"#.utf8))
        XCTAssertNil(pending.detail)
    }

    func testAnUnknownOrMissingStatusIsAnError() {
        for body in [#"{"status":"dancing"}"#, "{}", #"{"state":"ringing"}"#, "[]", "nope", #"{"status":5}"#] {
            XCTAssertThrowsError(try PbxApiClient.OriginatedCallStatus.parse(Data(body.utf8)), body) {
                XCTAssertEqual($0 as? OriginateError, .unknownStatus, body)
            }
        }
    }

    // MARK: Errors

    func testEveryErrorCodeHasItsOwnWords() {
        let codes = [400, 403, 404, 409, 422, 429]
        let messages = codes.map { OriginateError.api(statusCode: $0).message }
        XCTAssertEqual(Set(messages).count, codes.count)
        XCTAssertNotEqual(OriginateError.api(statusCode: 500).message, "")
    }

    func testCallingRulesSendTheUserToThisPhoneForEmergencyNumbers() {
        XCTAssertTrue(OriginateError.api(statusCode: 422).message.contains("emergency"))
        XCTAssertEqual(OriginateError.emergency.message, OriginateError.api(statusCode: 422).message)
    }

    func testErrorsAreMappedFromTheApi() {
        let http = PbxApiClient.ApiError.httpError(statusCode: 409, message: "")
        XCTAssertEqual(OriginateError.from(http), .api(statusCode: 409))
        XCTAssertEqual(OriginateError.from(PbxSessionError.notSignedIn), .notSignedIn)
        XCTAssertEqual(OriginateError.from(URLError(.timedOut)), .other)
    }

    func testTheStatusErrorsHaveTheirOwnWords() {
        let errors: [OriginateError] = [.unknownStatus, .statusRejected(statusCode: 404), .lostContact, .timedOut]
        XCTAssertEqual(Set(errors.map(\.message)).count, errors.count)
        XCTAssertNotEqual(OriginateError.statusRejected(statusCode: 401).message,
                          OriginateError.statusRejected(statusCode: 404).message)
    }

    // MARK: Model

    private final class FakeBackend: OriginateBackend {
        var deviceList: [UserDevice] = []
        var placeResult: Result<String, Error> = .success("c-1")
        var statuses: [PbxApiClient.OriginatedCallStatus.State] = []
        var statusError: Error?
        var statusDetail: String?
        var deviceError: Error?
        private(set) var deviceCalls = 0
        private(set) var placed: [(destination: String, deviceId: String)] = []
        private(set) var statusCalls = 0

        func devices() async throws -> [UserDevice] {
            deviceCalls += 1
            if let deviceError { throw deviceError }
            return deviceList
        }
        func placeCall(destination: String, deviceId: String) async throws -> String {
            placed.append((destination, deviceId))
            return try placeResult.get()
        }
        func status(callId: String) async throws -> PbxApiClient.OriginatedCallStatus {
            defer { statusCalls += 1 }
            if let statusError { throw statusError }
            let state = statuses.isEmpty ? .pending : statuses[min(statusCalls, statuses.count - 1)]
            return PbxApiClient.OriginatedCallStatus(status: state, detail: statusDetail)
        }
    }

    @MainActor
    private func model(_ backend: FakeBackend, own: String? = "me") -> OriginateModel {
        OriginateModel(backend: backend, ownRegistrationId: { own }, sleeper: { _ in })
    }

    func testOnlyDevicesThatCanPlaceCallsAreOffered() {
        let offered = OriginateModel.offered(
            [device("me"), device("a"), device("b", canPlace: false), device("c", online: false)],
            ownRegistrationId: "me")
        XCTAssertEqual(offered.map(\.registrationId), ["a"])
    }

    @MainActor
    func testLoadingDevicesFiltersThem() async {
        let backend = FakeBackend()
        backend.deviceList = [device("me"), device("a"), device("b", canPlace: false)]
        let model = model(backend)
        await model.loadDevices()
        XCTAssertEqual(model.devices.map(\.registrationId), ["a"])
    }

    func testWithoutAKnownOwnRegistrationNothingIsOffered() {
        let all = [device("me"), device("a")]
        XCTAssertTrue(OriginateModel.offered(all, ownRegistrationId: nil).isEmpty)
    }

    @MainActor
    func testDevicesAreLoadedOncePerAccount() async {
        let backend = FakeBackend()
        backend.deviceList = [device("a")]
        let model = model(backend)
        await model.loadDevicesIfNeeded()
        await model.loadDevicesIfNeeded()
        XCTAssertEqual(backend.deviceCalls, 1)
        await model.loadDevices()
        XCTAssertEqual(backend.deviceCalls, 2)
        model.reset()
        await model.loadDevicesIfNeeded()
        XCTAssertEqual(backend.deviceCalls, 3)
    }

    @MainActor
    func testAFailedLoadClearsTheListAndIsTriedAgain() async {
        let backend = FakeBackend()
        backend.deviceList = [device("a")]
        let model = model(backend)
        await model.loadDevicesIfNeeded()
        XCTAssertEqual(model.devices.count, 1)
        backend.deviceError = PbxApiClient.ApiError.httpError(statusCode: 401, message: "")
        await model.loadDevices()
        XCTAssertTrue(model.devices.isEmpty)
        backend.deviceError = nil
        await model.loadDevicesIfNeeded()
        XCTAssertEqual(model.devices.count, 1)
    }

    @MainActor
    func testResetForgetsTheDevicesOfTheLastAccount() async {
        let backend = FakeBackend()
        backend.deviceList = [device("a")]
        let model = model(backend)
        await model.loadDevices()
        model.reset()
        XCTAssertTrue(model.devices.isEmpty)
    }

    @MainActor
    func testTheMenuNeedsADeviceAndASafeNumber() async {
        let backend = FakeBackend()
        let model = model(backend)
        XCTAssertFalse(model.offersMenu(for: "5551234"))
        backend.deviceList = [device("a")]
        await model.loadDevices()
        XCTAssertTrue(model.offersMenu(for: "5551234"))
        XCTAssertFalse(model.offersMenu(for: ""))
        for number in ["911", "112", "sip:911@pbx.example.com"] {
            XCTAssertFalse(model.offersMenu(for: number), number)
        }
    }

    @MainActor
    func testACallFollowsTheStatusToConnected() async {
        let backend = FakeBackend()
        backend.statuses = [.pending, .ringing, .connected]
        let model = model(backend)
        await model.call("+14155550142", from: device("desk"))
        XCTAssertEqual(backend.placed.first?.destination, "+14155550142")
        XCTAssertEqual(backend.placed.first?.deviceId, "desk")
        await model.waitForFollow()
        XCTAssertEqual(model.progress, .connected(device: "desk"))
        XCTAssertFalse(model.isBusy)
    }

    @MainActor
    func testProgressShowsRingingWhileTheDeviceRings() async {
        let backend = FakeBackend()
        backend.statuses = [.ringing, .ringing, .ringing]
        let model = OriginateModel(backend: backend, ownRegistrationId: { nil }, sleeper: { _ in
            throw CancellationError()
        })
        await model.call("5551234", from: device("desk"))
        await model.waitForFollow()
        XCTAssertEqual(model.progress, .ringing(device: "desk"))
        XCTAssertTrue(model.isBusy)
        XCTAssertEqual(model.message, "Answer the call on desk to place it.")
    }

    @MainActor
    func testAFailedCallSaysSo() async {
        let backend = FakeBackend()
        backend.statuses = [.ringing, .failed]
        let model = model(backend)
        await model.call("5551234", from: device("desk"))
        await model.waitForFollow()
        XCTAssertEqual(model.progress, .failed(.failed(detail: nil)))
    }

    @MainActor
    func testAFailedCallShowsTheDetailThePbxGave() async {
        let backend = FakeBackend()
        backend.statuses = [.failed]
        backend.statusDetail = "Device declined"
        let model = model(backend)
        await model.call("5551234", from: device("desk"))
        await model.waitForFollow()
        XCTAssertEqual(model.progress, .failed(.failed(detail: "Device declined")))
        XCTAssertEqual(model.progress.message, "Device declined")
    }

    func testAFailureWithBlankDetailUsesTheGenericMessage() {
        for detail in [nil, "", "   "] {
            XCTAssertEqual(OriginateError.failed(detail: detail).message, OriginateError.other.message)
        }
    }

    @MainActor
    func testAnExpiredCallSaysSo() async {
        let backend = FakeBackend()
        backend.statuses = [.expired]
        let model = model(backend)
        await model.call("5551234", from: device("desk"))
        await model.waitForFollow()
        XCTAssertEqual(model.progress, .failed(.expired))
    }

    @MainActor
    func testACallTheServerNeverSettlesTimesOut() async {
        let backend = FakeBackend()
        backend.statuses = [.pending]
        let model = model(backend)
        await model.call("5551234", from: device("desk"))
        await model.waitForFollow()
        XCTAssertEqual(model.progress, .failed(.timedOut))
    }

    @MainActor
    func testARejectedStatusPollFailsAtOnce() async {
        for code in [401, 403, 404] {
            let backend = FakeBackend()
            backend.statusError = PbxApiClient.ApiError.httpError(statusCode: code, message: "")
            let model = model(backend)
            await model.call("5551234", from: device("desk"))
            await model.waitForFollow()
            XCTAssertEqual(model.progress, .failed(.statusRejected(statusCode: code)), "code \(code)")
            XCTAssertEqual(backend.statusCalls, 1)
            XCTAssertFalse(model.isBusy)
        }
    }

    @MainActor
    func testAnUnknownStatusFailsAtOnce() async {
        let backend = FakeBackend()
        backend.statusError = OriginateError.unknownStatus
        let model = model(backend)
        await model.call("5551234", from: device("desk"))
        await model.waitForFollow()
        XCTAssertEqual(model.progress, .failed(.unknownStatus))
        XCTAssertEqual(backend.statusCalls, 1)
    }

    @MainActor
    func testAPollThatKeepsFailingGivesUpWithAMessage() async {
        let backend = FakeBackend()
        backend.statusError = URLError(.notConnectedToInternet)
        let model = model(backend)
        await model.call("5551234", from: device("desk"))
        await model.waitForFollow()
        XCTAssertEqual(model.progress, .failed(.lostContact))
        XCTAssertEqual(backend.statusCalls, OriginateModel.maxPollFailures)
    }

    @MainActor
    func testEveryHttpErrorIsReported() async {
        for code in [400, 403, 404, 409, 422, 429, 500] {
            let backend = FakeBackend()
            backend.placeResult = .failure(PbxApiClient.ApiError.httpError(statusCode: code, message: ""))
            let model = model(backend)
            await model.call("5551234", from: device("desk"))
            XCTAssertEqual(model.progress, .failed(.api(statusCode: code)), "code \(code)")
            XCTAssertFalse(model.isBusy)
            XCTAssertEqual(backend.statusCalls, 0)
        }
    }

    @MainActor
    func testEmergencyNumbersNeverReachThePbx() async {
        let backend = FakeBackend()
        let model = model(backend)
        for number in ["911", "112", "sip:911@pbx.example.com"] {
            await model.call(number, from: device("desk"))
            XCTAssertEqual(model.progress, .failed(.emergency), number)
        }
        XCTAssertTrue(backend.placed.isEmpty)
    }

    @MainActor
    func testASecondCallWaitsForTheFirst() async {
        let backend = FakeBackend()
        backend.statuses = [.ringing]
        let model = OriginateModel(backend: backend, ownRegistrationId: { nil }, sleeper: { _ in
            throw CancellationError()
        })
        await model.call("5551234", from: device("desk"))
        await model.waitForFollow()
        await model.call("5559999", from: device("desk"))
        XCTAssertEqual(backend.placed.count, 1)
    }

    @MainActor
    func testDismissClearsAFinishedCallOnly() async {
        let backend = FakeBackend()
        backend.placeResult = .failure(PbxApiClient.ApiError.httpError(statusCode: 409, message: ""))
        let model = model(backend)
        await model.call("5551234", from: device("desk"))
        model.dismiss()
        XCTAssertEqual(model.progress, .idle)
    }

    // MARK: Requesting side

    @MainActor
    func testAPhoneTargetIsToldToAnswerOnThePhoneWhilePendingAndRinging() async {
        for status in [PbxApiClient.OriginatedCallStatus.State.pending, .ringing] {
            let backend = FakeBackend()
            backend.statuses = [status, status]
            let model = OriginateModel(backend: backend, ownRegistrationId: { nil }, sleeper: { _ in
                throw CancellationError()
            })
            let iphone = UserDevice(registrationId: "p", label: "Josh's iPhone", userAgent: nil, transport: nil,
                                    online: true, canPlaceCalls: true)
            await model.call("5551234", from: iphone)
            await model.waitForFollow()
            XCTAssertEqual(model.message, "Answer on your phone to place the call", "\(status)")
        }
    }

    @MainActor
    func testADeskPhoneKeepsTheOrdinaryWords() async {
        let backend = FakeBackend()
        backend.statuses = [.ringing]
        let model = OriginateModel(backend: backend, ownRegistrationId: { nil }, sleeper: { _ in
            throw CancellationError()
        })
        await model.call("5551234", from: device("desk"))
        await model.waitForFollow()
        XCTAssertEqual(model.message, "Answer the call on desk to place it.")
    }

    func testWhichDevicesArePhones() {
        func named(_ label: String?, ua: String? = nil) -> UserDevice {
            UserDevice(registrationId: "r", label: label, userAgent: ua, transport: nil, online: true)
        }
        XCTAssertTrue(named("Josh's iPhone").isPhone)
        XCTAssertTrue(named(nil, ua: "AriaMobile/0.9 (Android 15)").isPhone)
        XCTAssertTrue(named("Pixel", ua: "Aria Android").isPhone)
        XCTAssertFalse(named("Desk phone").isPhone)
        XCTAssertFalse(named("Aria on Mac").isPhone)
    }

    // MARK: Marker

    private let id1 = "6f1c2a9e-3b4d-4e5f-8a7b-1c2d3e4f5a6b"

    func testThePushNamesTheCallAndTheNumber() throws {
        let payload: [AnyHashable: Any] = ["callToken": "t", "callerUri": "Call to 4155550142",
                                           "originateId": id1, "originateTo": "+14155550142"]
        let push = try IncomingPush.parse(payload, configuredGateway: gateway).get()
        XCTAssertEqual(push.originate, OriginateTarget(id: id1, to: "+14155550142"))
    }

    func testAMarkerIsStrictNotCleanedUp() throws {
        let bad: [(String?, String?)] = [
            (id1, nil), (nil, "5551234"), ("o-1", "5551234"), (id1, "abc"), (id1, "+"), (id1, ""),
            (id1, "+1 (415) 555-0142"), (id1, "sip:evil@x"), (id1, "*67#"),
            (id1, String(repeating: "1", count: 33)), (id1 + "0", "5551234"), (String(id1.dropFirst()), "5551234"),
            (id1.replacingOccurrences(of: "-", with: ""), "5551234"), (id1, "5551234\n"), (id1, "٣٤٥"),
        ]
        for (id, to) in bad {
            var payload: [AnyHashable: Any] = ["callToken": "t"]
            if let id { payload["originateId"] = id }
            if let to { payload["originateTo"] = to }
            let push = try IncomingPush.parse(payload, configuredGateway: gateway).get()
            XCTAssertNil(push.originate, "\(String(describing: id)) / \(String(describing: to))")
            XCTAssertNil(OriginateMarkerRules.target(id: id, to: to))
        }
    }

    func testAGoodMarkerIsAccepted() {
        XCTAssertNotNil(OriginateMarkerRules.target(id: id1.uppercased(), to: "5551234"))
        XCTAssertNotNil(OriginateMarkerRules.target(id: id1, to: String(repeating: "9", count: 32)))
        XCTAssertNotNil(OriginateMarkerRules.target(id: id1, to: "+1"))
    }

    func testTheOfferMustRepeatTheMarkerOfThePush() {
        let pushed = OriginateTarget(id: id1, to: "+14155550142")
        XCTAssertTrue(OriginateGuard.offerMatches(pushed: pushed, offered: pushed))
        XCTAssertFalse(OriginateGuard.offerMatches(pushed: pushed, offered: nil))
        XCTAssertFalse(OriginateGuard.offerMatches(pushed: nil, offered: pushed))
        XCTAssertFalse(OriginateGuard.offerMatches(pushed: pushed, offered: OriginateTarget(id: id1, to: "+14155550143")))
        XCTAssertFalse(OriginateGuard.offerMatches(pushed: pushed,
                                                   offered: OriginateTarget(id: "11111111-1111-4111-8111-111111111111", to: pushed.to)))
        XCTAssertTrue(OriginateGuard.offerMatches(pushed: nil, offered: nil))
    }

    func testTheRingSaysWhoseCallItIsWithTheFormattedNumber() {
        let formatted = PhoneFormat(country: "US").listed("+14155550142")
        XCTAssertEqual(OriginateLabel.callKitName(to: "+14155550142", country: "US"), "Your call to \(formatted)")
        XCTAssertEqual(OriginateLabel.callKitName(to: "+14155550142", name: "Ada", country: "US"), "Your call to Ada")
        XCTAssertEqual(OriginateLabel.callKitName(to: "+14155550142", name: "", country: "US"), "Your call to \(formatted)")
    }

    // MARK: Once per id

    private func freshDefaults() -> UserDefaults {
        let suite = "originate-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    func testAnIdIsClaimedOnce() {
        let store = OriginateOnceStore(defaults: freshDefaults())
        XCTAssertTrue(store.claim(id1))
        XCTAssertFalse(store.claim(id1))
        XCTAssertFalse(store.claim(id1.uppercased()))
        XCTAssertTrue(store.claim("11111111-1111-4111-8111-111111111111"))
    }

    func testAClaimSurvivesARelaunch() {
        let defaults = freshDefaults()
        XCTAssertTrue(OriginateOnceStore(defaults: defaults).claim(id1))
        XCTAssertFalse(OriginateOnceStore(defaults: defaults).claim(id1))
    }

    func testTheStoreForgetsOnlyTheOldest() {
        let store = OriginateOnceStore(defaults: freshDefaults(), limit: 3)
        let ids = (1...4).map { "0000000\($0)-0000-4000-8000-000000000000" }
        ids.forEach { XCTAssertTrue(store.claim($0)) }
        XCTAssertTrue(store.claim(ids[0]))
        XCTAssertFalse(store.claim(ids[3]))
    }

    func testDialingNeedsAFreshIdAndNoEmergencyNumber() {
        let store = OriginateOnceStore(defaults: freshDefaults())
        let target = OriginateTarget(id: id1, to: "+14155550142")
        XCTAssertTrue(OriginateGuard.mayDial(target, store: store))
        XCTAssertFalse(OriginateGuard.mayDial(target, store: store))
        let emergency = OriginateTarget(id: "11111111-1111-4111-8111-111111111111", to: "911")
        XCTAssertFalse(OriginateGuard.mayDial(emergency, store: store))
        // A refused emergency number does not use up its id.
        XCTAssertTrue(store.claim(emergency.id))
    }

    // MARK: Polling the gateway

    private final class Clock {
        var elapsed: TimeInterval = 0
    }

    private func run(
        _ target: OriginateTarget,
        clock: Clock = Clock(),
        advance: ((TimeInterval) -> TimeInterval)? = nil,
        fetch: @escaping () throws -> OriginateTarget?
    ) -> (OriginateOutcome, sleeps: [TimeInterval], fetches: Int) {
        var sleeps: [TimeInterval] = []
        var fetches = 0
        let outcome = OriginatePoller.run(
            expected: target,
            fetch: { fetches += 1; return try fetch() },
            now: { clock.elapsed },
            sleep: { sleeps.append($0); clock.elapsed += advance?($0) ?? $0 }
        )
        return (outcome, sleeps, fetches)
    }

    private var expected: OriginateTarget { OriginateTarget(id: id1, to: "+14155550142") }

    func testItPollsEveryHalfSecondUntilTheReferShows() {
        var answers: [OriginateTarget?] = [nil, nil, nil]
        let result = run(expected) { answers.isEmpty ? self.expected : answers.removeFirst() }
        XCTAssertEqual(result.0, .dial(expected))
        XCTAssertEqual(result.sleeps, [0.5, 0.5, 0.5])
        XCTAssertEqual(result.fetches, 4)
    }

    func testTheDeadlineIsElapsedTimeNotACount() {
        // Each sleep takes three times as long as asked (a stalled app): the
        // deadline still lands at 15 s of real time, after far fewer polls.
        let result = run(expected, advance: { $0 * 3 }) { nil }
        XCTAssertEqual(result.0, .failed)
        XCTAssertLessThan(result.fetches, 30)
        XCTAssertGreaterThanOrEqual(result.fetches, 10)
    }

    func testAnUnansweredPollEndsAtFifteenSeconds() {
        let clock = Clock()
        let result = run(expected, clock: clock) { nil }
        XCTAssertEqual(result.0, .failed)
        XCTAssertEqual(clock.elapsed, 15, accuracy: 0.51)
    }

    func testSlowFetchesCountAgainstTheDeadline() {
        let clock = Clock()
        let result = run(expected, clock: clock) { clock.elapsed += 4; return nil }
        XCTAssertEqual(result.0, .failed)
        XCTAssertLessThanOrEqual(result.fetches, 4)
    }

    func testAReferThatDiffersIsRefusedAndNothingIsDialed() {
        for other in [OriginateTarget(id: id1, to: "+14155550143"),
                      OriginateTarget(id: "11111111-1111-4111-8111-111111111111", to: "+14155550142")] {
            let result = run(expected) { other }
            XCTAssertEqual(result.0, .refused)
            XCTAssertEqual(result.fetches, 1)
        }
    }

    func testTheCoreRefusingTheReferStopsAtOnce() {
        let result = run(expected) { throw MobileError.InvalidState(message: "differs") }
        XCTAssertEqual(result.0, .refused)
        XCTAssertEqual(result.fetches, 1)
    }

    func testACallThatEndedWithoutAReferFailsAtOnce() {
        let result = run(expected) { throw MobileError.CallFailed(message: "ended") }
        XCTAssertEqual(result.0, .failed)
        XCTAssertEqual(result.fetches, 1)
    }

    func testTransientErrorsKeepPollingUntilTheReferShows() {
        var errors: [MobileError] = [.AuthenticationError(message: "401"), .NetworkError(message: "x"), .Timeout(message: "t")]
        let result = run(expected) {
            if errors.isEmpty { return self.expected }
            throw errors.removeFirst()
        }
        XCTAssertEqual(result.0, .dial(expected))
        XCTAssertEqual(result.fetches, 4)
    }

    func testTransientErrorsThatNeverClearFailAtTheDeadline() {
        let result = run(expected) { throw MobileError.NetworkError(message: "down") }
        XCTAssertEqual(result.0, .failed)
    }

    func testAnUnexpectedErrorIsTransientToo() {
        var first = true
        let result = run(expected) {
            if first { first = false; throw URLError(.notConnectedToInternet) }
            return self.expected
        }
        XCTAssertEqual(result.0, .dial(expected))
    }

    // MARK: History

    private func originateCall() -> ActiveCall {
        var call = ActiveCall(uuid: UUID(), callToken: "t", remoteUri: "+14155550142", remoteName: nil,
                              direction: .inbound, state: .incoming)
        call.originate = expected
        return call
    }

    func testTheOriginateLegWritesNoHistoryRow() {
        let call = originateCall()
        XCTAssertFalse(CallManager.recordsHistory(call))
        XCTAssertFalse(CallManager.notifiesMissedCall(call, outcome: .missed))
        for outcome in [CallOutcome.missed, .rejected, .failed, .cancelled, .answered] {
            XCTAssertFalse(CallManager.recordsHistory(call), "\(outcome)")
        }
    }

    func testAnOrdinaryCallStillWritesHistory() {
        let call = ActiveCall(uuid: UUID(), callToken: "t", remoteUri: "1", remoteName: nil,
                              direction: .inbound, state: .incoming)
        XCTAssertTrue(CallManager.recordsHistory(call))
        XCTAssertTrue(CallManager.notifiesMissedCall(call, outcome: .missed))
        XCTAssertEqual(CallRecord(call: call, outcome: .missed).direction, .inbound)
    }

    func testTheOutgoingCallIsAnOrdinaryOutgoingRow() {
        let call = ActiveCall(uuid: UUID(), callToken: nil, remoteUri: "+14155550142", remoteName: nil,
                              direction: .outbound, state: .connecting)
        XCTAssertTrue(CallManager.recordsHistory(call))
        XCTAssertEqual(CallRecord(call: call, outcome: .answered).direction, .outbound)
    }

    // MARK: Registration

    func testNewBuildsRegisterAsAbleToPlaceCalls() {
        let sip = SipCredentials(username: "u", password: "p", domain: "d", registrar: "r", transport: "udp", port: 5060, authUsername: nil, displayName: "n")
        let registration = SipEngineManager.registration(pushToken: "t", alertToken: nil, bundleId: "b", sip: sip)
        XCTAssertTrue(registration.originate)
        XCTAssertEqual(registration.platform, "ios")
    }
}
