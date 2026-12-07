import AriaKit
import XCTest
@testable import AriaWatch

@MainActor
final class RemoteCallModelTests: XCTestCase {
    private let desk = UserDevice(registrationId: "r1", label: "Desk phone", userAgent: "Yealink T54W",
                                  transport: "udp", online: true, canPlaceCalls: true)

    private func status(_ state: PbxApiClient.OriginatedCallStatus.State)
        -> Result<PbxApiClient.OriginatedCallStatus, Error> {
        .success(PbxApiClient.OriginatedCallStatus(status: state, detail: nil))
    }

    func testRingingThenConnected() async {
        let pbx = FakeWatchPBX()
        pbx.statuses = [status(.pending), status(.ringing), status(.connected)]
        var seen: [RemoteCallModel.Phase] = []
        var model: RemoteCallModel!
        model = RemoteCallModel(pbx: pbx, sleeper: { _ in seen.append(model.phase) })
        pbx.onPlaceCall = { seen.append(model.phase) }
        await model.start(destination: "+1 (303) 555-0100", device: desk)
        XCTAssertEqual(seen, [.contacting("Desk phone"), .contacting("Desk phone"), .ringing("Desk phone")])
        XCTAssertEqual(model.phase, .connected("Desk phone"))
        XCTAssertEqual(pbx.placed.map(\.destination), ["+13035550100"])
        XCTAssertEqual(pbx.placed.map(\.deviceId), ["r1"])
        XCTAssertEqual(pbx.statusAsks, ["call-1", "call-1", "call-1"])
    }

    func testConflictIsStated() async {
        let pbx = FakeWatchPBX()
        pbx.placeResult = .failure(PbxApiClient.ApiError.httpError(statusCode: 409, message: "offline"))
        let model = RemoteCallModel(pbx: pbx, sleeper: { _ in })
        await model.start(destination: "102", device: desk)
        XCTAssertEqual(model.phase, .failed(.api(statusCode: 409)))
        XCTAssertEqual(OriginateError.api(statusCode: 409).watchMessage,
                       "That device is offline or cannot place calls right now.")
    }

    /// The watch's own wording: emergency numbers open its phone app, not
    /// "this phone".
    func testEmergencyRefusalUsesTheWatchWording() {
        let watchWording = "Calling rules do not allow this call from another device. "
            + "Emergency numbers open the phone app on your watch."
        XCTAssertEqual(OriginateError.emergency.watchMessage, watchWording)
        XCTAssertEqual(OriginateError.api(statusCode: 422).watchMessage, watchWording)
    }

    func testGoneDeviceIsStated() async {
        let pbx = FakeWatchPBX()
        pbx.placeResult = .failure(PbxApiClient.ApiError.httpError(statusCode: 404, message: "gone"))
        let model = RemoteCallModel(pbx: pbx, sleeper: { _ in })
        await model.start(destination: "102", device: desk)
        XCTAssertEqual(model.phase, .failed(.api(statusCode: 404)))
        XCTAssertEqual(OriginateError.api(statusCode: 404).watchMessage, "That device is no longer on your account.")
    }

    func testLostContact() async {
        let pbx = FakeWatchPBX()
        pbx.statuses = [.failure(URLError(.notConnectedToInternet))]
        let model = RemoteCallModel(pbx: pbx, sleeper: { _ in })
        await model.start(destination: "102", device: desk)
        XCTAssertEqual(model.phase, .failed(.lostContact))
        XCTAssertEqual(pbx.statusAsks.count, 3)
    }

    func testEmergencyNeverReachesThePBX() async {
        let pbx = FakeWatchPBX()
        let model = RemoteCallModel(pbx: pbx, sleeper: { _ in })
        for dial in ["911", "sip:112@pbx", " 9-1-1 "] {
            await model.start(destination: dial, device: desk)
            XCTAssertEqual(model.phase, .failed(.emergency), dial)
        }
        XCTAssertTrue(pbx.placed.isEmpty)
    }

    func testFeatureCodeNeverReachesThePBX() async {
        let pbx = FakeWatchPBX()
        let model = RemoteCallModel(pbx: pbx, sleeper: { _ in })
        await model.start(destination: "*97", device: desk)
        XCTAssertEqual(model.phase, .failed(.api(statusCode: 400)))
        XCTAssertTrue(pbx.placed.isEmpty)
    }

    func testCancelStopsPolling() async {
        let pbx = FakeWatchPBX()
        pbx.statuses = [status(.ringing)]
        var model: RemoteCallModel!
        model = RemoteCallModel(pbx: pbx, sleeper: { _ in model.cancel() })
        await model.start(destination: "102", device: desk)
        XCTAssertEqual(pbx.statusAsks.count, 1)
        XCTAssertEqual(model.phase, .idle)
    }

    func testSessionEndedIsReported() async {
        let pbx = FakeWatchPBX()
        pbx.placeResult = .failure(PbxSessionError.notSignedIn)
        var ended = 0
        let model = RemoteCallModel(pbx: pbx, sleeper: { _ in }, sessionEnded: { ended += 1 })
        await model.start(destination: "102", device: desk)
        XCTAssertEqual(model.phase, .failed(.notSignedIn))
        XCTAssertEqual(ended, 1)
    }

    func testDeviceNameFallsBack() {
        XCTAssertEqual(desk.watchName, "Desk phone")
        let bare = UserDevice(registrationId: "x", label: "", userAgent: nil, transport: nil, online: true)
        XCTAssertEqual(bare.watchName, "Device")
    }
}

final class LastChoiceStoreTests: XCTestCase {
    func testRoundTripsAndIsWipedWithTheAccount() {
        let (store, defaults) = makeTestStore()
        let choice = UserDefaultsLastChoiceStore(defaults: defaults)
        XCTAssertNil(choice.last)
        choice.last = .device(registrationId: "r1")
        XCTAssertEqual(UserDefaultsLastChoiceStore(defaults: defaults).last, .device(registrationId: "r1"))
        choice.last = .watch
        XCTAssertEqual(choice.last, .watch)
        XCTAssertNotNil(defaults.object(forKey: "talkOn.last"))
        store.wipe()
        XCTAssertNil(choice.last)
    }
}

final class EmergencyHandoffTests: XCTestCase {
    func testOpensTelForEmergencyOnly() {
        var opened: [URL] = []
        let saved = EmergencyHandoff.openURL
        EmergencyHandoff.openURL = { opened.append($0) }
        defer { EmergencyHandoff.openURL = saved }
        XCTAssertTrue(EmergencyHandoff.open("sip:911@pbx"))
        XCTAssertFalse(EmergencyHandoff.open("102"))
        XCTAssertEqual(opened.map(\.absoluteString), ["tel:911"])
    }
}
