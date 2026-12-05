import AriaKit
import XCTest
@testable import AriaWatch

@MainActor
final class ForwardingModelTests: XCTestCase {
    private func forward(_ id: String, _ type: PbxApiClient.ForwardType, _ destination: String,
                         enabled: Bool = true, timeout: Int = 20) -> PbxApiClient.CallForward {
        PbxApiClient.CallForward(id: id, forwardType: type, destination: destination,
                                 ringTimeoutSecs: timeout, enabled: enabled)
    }

    private func loaded(dnd: Bool = false, _ forwards: [PbxApiClient.CallForward] = [])
        async -> (ForwardingModel, FakeWatchPBX) {
        let pbx = FakeWatchPBX()
        pbx.dndState = .success(dnd)
        pbx.forwardList = .success(forwards)
        let model = ForwardingModel(pbx: pbx, sessionEnded: {})
        await model.refresh()
        return (model, pbx)
    }

    func testLoadsDndAndForwards() async {
        let (model, _) = await loaded(dnd: true, [forward("f1", .busy, "+13035550100")])
        XCTAssertEqual(model.dnd, true)
        XCTAssertEqual(model.forwards.map(\.id), ["f1"])
        XCTAssertNil(model.error)
    }

    func testLoadFailureIsShown() async {
        let pbx = FakeWatchPBX()
        pbx.dndState = .failure(URLError(.timedOut))
        let model = ForwardingModel(pbx: pbx, sessionEnded: {})
        await model.refresh()
        XCTAssertNil(model.dnd)
        XCTAssertNotNil(model.error)
    }

    func testDndToggleCallsThePBX() async {
        let (model, pbx) = await loaded()
        await model.setDnd(true)
        XCTAssertEqual(pbx.dnd, [true])
        XCTAssertEqual(model.dnd, true)
    }

    func testDndFailureRevertsAndShowsTheError() async {
        let (model, pbx) = await loaded()
        pbx.dndResult = .failure(URLError(.notConnectedToInternet))
        await model.setDnd(true)
        XCTAssertEqual(model.dnd, false)
        XCTAssertNotNil(model.error)
    }

    func testDisablingKeepsDestination() async {
        let (model, pbx) = await loaded([forward("f1", .busy, "+13035550100")])
        let done = await model.setEnabled(.busy, false)
        XCTAssertTrue(done)
        XCTAssertEqual(pbx.forwardCalls, [.update(id: "f1", destination: "+13035550100", ringTimeoutSecs: 20, enabled: false)])
        XCTAssertEqual(model.forwards.first?.enabled, false)
    }

    func testEnablingWithoutDestinationAsksForOne() async {
        let (model, pbx) = await loaded()
        let done = await model.setEnabled(.busy, true)
        XCTAssertFalse(done)
        XCTAssertEqual(pbx.forwardCalls, [])
    }

    func testNewForwardUsesDefaultTimeout() async {
        let (model, pbx) = await loaded()
        await model.setDestination(.noAnswer, "+13035550100", enabling: true)
        XCTAssertEqual(pbx.forwardCalls, [.create(type: .noAnswer, destination: "+13035550100", ringTimeoutSecs: 20, enabled: true)])
        XCTAssertEqual(model.forwards.map(\.forwardType), [.noAnswer])
    }

    func testChangingDestinationKeepsTimeoutAndSwitch() async {
        let (model, pbx) = await loaded([forward("f1", .noAnswer, "102", enabled: false, timeout: 45)])
        await model.setDestination(.noAnswer, "103")
        XCTAssertEqual(pbx.forwardCalls, [.update(id: "f1", destination: "103", ringTimeoutSecs: 45, enabled: false)])
    }

    func testServerRefusalIsShownAndSwitchUnchanged() async {
        let (model, pbx) = await loaded([forward("f1", .busy, "+13035550100", enabled: false)])
        pbx.forwardResult = .failure(PbxApiClient.ApiError.httpError(statusCode: 422, message: "Not a valid number"))
        let done = await model.setEnabled(.busy, true)
        XCTAssertTrue(done)
        XCTAssertEqual(model.error, "Not a valid number")
        XCTAssertEqual(model.forwards.first?.enabled, false)
    }

    func testEmergencyDestinationNeverSent() async {
        let (model, pbx) = await loaded()
        await model.setDestination(.unconditional, "911", enabling: true)
        XCTAssertEqual(model.error, "Calls can't be forwarded to emergency numbers.")
        XCTAssertEqual(pbx.forwardCalls, [])
    }

    /// A forwards failure after DND loads leaves the switches locked, so a
    /// toggle can't create a second forward over an empty list (409).
    func testForwardsFailureAfterDndLeavesTheSwitchesLocked() async {
        let pbx = FakeWatchPBX()
        pbx.dndState = .success(true)
        pbx.forwardList = .failure(URLError(.timedOut))
        let model = ForwardingModel(pbx: pbx, sessionEnded: {})
        await model.refresh()
        XCTAssertNil(model.dnd)
        XCTAssertEqual(model.forwards.map(\.id), [])
        XCTAssertNotNil(model.error)
    }

    func testReloadFailureKeepsTheLoadedState() async {
        let (model, pbx) = await loaded(dnd: true, [forward("f1", .busy, "+13035550100")])
        pbx.forwardList = .failure(URLError(.timedOut))
        await model.refresh()
        XCTAssertEqual(model.dnd, true)
        XCTAssertEqual(model.forwards.map(\.id), ["f1"])
        XCTAssertNotNil(model.error)
    }

    /// A forward to an emergency number set elsewhere is never switched on
    /// from the watch.
    func testReenablingAnEmergencyForwardIsRefused() async {
        let (model, pbx) = await loaded([forward("f1", .unconditional, "9-1-1", enabled: false)])
        let done = await model.setEnabled(.unconditional, true)
        XCTAssertTrue(done)
        XCTAssertEqual(model.error, "Calls can't be forwarded to emergency numbers.")
        XCTAssertEqual(pbx.forwardCalls, [])
        XCTAssertEqual(model.forwards.first?.enabled, false)
    }

    func testDisablingAnEmergencyForwardIsAllowed() async {
        let (model, pbx) = await loaded([forward("f1", .unconditional, "911")])
        _ = await model.setEnabled(.unconditional, false)
        XCTAssertEqual(pbx.forwardCalls, [.update(id: "f1", destination: "911", ringTimeoutSecs: 20, enabled: false)])
    }

    func testRefusedSignInEndsTheSession() async {
        let pbx = FakeWatchPBX()
        pbx.dndState = .failure(PbxSessionError.notSignedIn)
        var ended = 0
        let model = ForwardingModel(pbx: pbx, sessionEnded: { ended += 1 })
        await model.refresh()
        XCTAssertEqual(ended, 1)
    }
}
