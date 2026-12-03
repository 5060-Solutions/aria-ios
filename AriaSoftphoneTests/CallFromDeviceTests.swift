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

    func testEveryStatusDecodes() throws {
        for name in ["pending", "ringing", "connected", "failed", "expired"] {
            let status = try PbxApiClient.jsonDecoder.decode(PbxApiClient.OriginatedCallStatus.self,
                                                            from: Data(#"{"status":"\#(name)"}"#.utf8))
            XCTAssertEqual(status.status.rawValue, name)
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

    // MARK: Model

    private final class FakeBackend: OriginateBackend {
        var deviceList: [UserDevice] = []
        var placeResult: Result<String, Error> = .success("c-1")
        var statuses: [PbxApiClient.OriginatedCallStatus.State] = []
        private(set) var placed: [(destination: String, deviceId: String)] = []
        private(set) var statusCalls = 0

        func devices() async throws -> [UserDevice] { deviceList }
        func placeCall(destination: String, deviceId: String) async throws -> String {
            placed.append((destination, deviceId))
            return try placeResult.get()
        }
        func status(callId: String) async throws -> PbxApiClient.OriginatedCallStatus {
            defer { statusCalls += 1 }
            let state = statuses.isEmpty ? .pending : statuses[min(statusCalls, statuses.count - 1)]
            return PbxApiClient.OriginatedCallStatus(status: state, detail: nil)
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
        XCTAssertEqual(model.progress.message, "Answer the call on desk to place it.")
    }

    @MainActor
    func testAFailedCallSaysSo() async {
        let backend = FakeBackend()
        backend.statuses = [.ringing, .failed]
        let model = model(backend)
        await model.call("5551234", from: device("desk"))
        await model.waitForFollow()
        XCTAssertEqual(model.progress, .failed(.failed))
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

    // MARK: Push that rings this phone

    func testThePushNamesTheCallAndTheNumber() throws {
        let payload: [AnyHashable: Any] = ["callToken": "t", "callerUri": "Call to 4155550142",
                                           "originateId": "o-1", "originateTo": "4155550142"]
        let push = try IncomingPush.parse(payload, configuredGateway: gateway).get()
        XCTAssertEqual(push.originateId, "o-1")
        XCTAssertEqual(push.originateTo, "4155550142")
    }

    func testAnIncompleteOriginatePushIsAnOrdinaryCall() throws {
        for extra in [["originateId": "o-1"], ["originateTo": "5551234"], ["originateId": "o", "originateTo": "abc"]] {
            var payload: [AnyHashable: Any] = ["callToken": "t"]
            extra.forEach { payload[$0.key] = $0.value }
            let push = try IncomingPush.parse(payload, configuredGateway: gateway).get()
            XCTAssertNil(push.originateId)
            XCTAssertNil(push.originateTo)
        }
    }

    func testOnlyDialableCharactersSurvive() {
        XCTAssertEqual(OriginateLabel.dialable("+1 (415) 555-0142"), "+14155550142")
        XCTAssertEqual(OriginateLabel.dialable("*67#"), "*67#")
        XCTAssertNil(OriginateLabel.dialable("sip:evil"))
        XCTAssertNil(OriginateLabel.dialable(""))
    }

    func testTheRingSaysWhoseCallItIs() {
        XCTAssertEqual(OriginateLabel.callKitName(to: "4155550142"), "Your call to 4155550142")
        XCTAssertEqual(OriginateLabel.callKitName(to: "4155550142", name: "Ada"), "Your call to Ada")
        XCTAssertEqual(OriginateLabel.callKitName(to: "4155550142", name: ""), "Your call to 4155550142")
    }

    private func originateCall() -> ActiveCall {
        var call = ActiveCall(uuid: UUID(), callToken: "t", remoteUri: "4155550142", remoteName: nil,
                              direction: .inbound, state: .incoming)
        call.originateTo = "4155550142"
        return call
    }

    func testTheCallIsRecordedAsOutgoingToTheNumber() {
        let record = CallRecord(call: originateCall(), outcome: .answered)
        XCTAssertEqual(record.direction, .outbound)
        XCTAssertEqual(record.remoteUri, "4155550142")
    }

    func testAnUnansweredOriginateRingIsNotAMissedCall() {
        let call = originateCall()
        XCTAssertEqual(CallManager.historyOutcome(call, .missed), .failed)
        XCTAssertEqual(CallManager.historyOutcome(call, .rejected), .cancelled)
        XCTAssertEqual(CallManager.historyOutcome(call, .answered), .answered)
        XCTAssertFalse(CallManager.notifiesMissedCall(call, outcome: .missed))
    }

    func testAnOrdinaryCallKeepsItsOutcome() {
        let call = ActiveCall(uuid: UUID(), callToken: "t", remoteUri: "1", remoteName: nil,
                              direction: .inbound, state: .incoming)
        XCTAssertEqual(CallManager.historyOutcome(call, .missed), .missed)
        XCTAssertTrue(CallManager.notifiesMissedCall(call, outcome: .missed))
        XCTAssertEqual(CallRecord(call: call, outcome: .missed).direction, .inbound)
    }
}
