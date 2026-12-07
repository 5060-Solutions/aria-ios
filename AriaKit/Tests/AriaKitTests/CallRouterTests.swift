import XCTest
@testable import AriaKit

final class CallRouterTests: XCTestCase {
    private let r1 = device("r1", label: "Desk")
    private let r2 = device("r2", label: "iPhone")

    private func options(_ destination: String, _ devices: [UserDevice]) -> [TalkOnOption] {
        TalkOnOptions.build(destination: destination, watchReason: .watchCallingLater, devices: devices)
    }

    private let emergencies = ["911", "tel:911", "sip:112@pbx", " 9-1-1 ", "999", "000"]

    func testTapShowsPicker() {
        let opts = options("102", [r1])
        XCTAssertEqual(CallRouter.pick("102", options: opts), .choose(opts, note: nil))
    }

    func testTapWithNoDevicesNotes() {
        let opts = options("102", [])
        XCTAssertEqual(CallRouter.pick("102", options: opts), .choose(opts, note: .noDevices))
    }

    func testTapEmergencyHandsOff() {
        for dial in emergencies {
            XCTAssertEqual(CallRouter.pick(dial, options: options(dial, [r1])), .emergency(dial), dial)
        }
    }

    func testEmergencyBeatsRememberedDevice() {
        for dial in emergencies {
            let route = CallRouter.quick(dial, last: .device(registrationId: "r1"),
                                         options: options(dial, [r1]), devices: [r1])
            XCTAssertEqual(route, .emergency(dial), dial)
        }
    }

    func testEmergencyBeatsChosenDevice() {
        for dial in emergencies {
            XCTAssertEqual(CallRouter.chosen(dial, choice: .device(registrationId: "r1"), devices: [r1]),
                           .emergency(dial), dial)
        }
    }

    func testQuickUsesRememberedDevice() {
        let route = CallRouter.quick("102", last: .device(registrationId: "r1"),
                                     options: options("102", [r2, r1]), devices: [r2, r1])
        XCTAssertEqual(route, .onDevice(destination: "102", device: r1))
    }

    func testQuickSendsNormalized() {
        let dial = "+1 (303) 555-0100"
        let route = CallRouter.quick(dial, last: .device(registrationId: "r1"),
                                     options: options(dial, [r1]), devices: [r1])
        XCTAssertEqual(route, .onDevice(destination: "+13035550100", device: r1))
    }

    func testStaleRememberedDeviceShowsPicker() {
        let opts = options("102", [r1])
        let route = CallRouter.quick("102", last: .device(registrationId: "r9"), options: opts, devices: [r1])
        XCTAssertEqual(route, .choose(opts, note: .deviceUnavailable))
    }

    func testRememberedWatchUnavailableShowsPicker() {
        let opts = options("102", [r1])
        let route = CallRouter.quick("102", last: .watch, options: opts, devices: [r1])
        XCTAssertEqual(route, .choose(opts, note: .watchCallingLater))
    }

    func testNothingRememberedShowsPicker() {
        let opts = options("102", [r1])
        XCTAssertEqual(CallRouter.quick("102", last: nil, options: opts, devices: [r1]), .choose(opts, note: nil))
    }

    func testNoDevicesNote() {
        let opts = options("102", [])
        XCTAssertEqual(CallRouter.quick("102", last: nil, options: opts, devices: []), .choose(opts, note: .noDevices))
        XCTAssertEqual(CallRouter.quick("102", last: .device(registrationId: "r1"), options: opts, devices: []),
                       .choose(opts, note: .noDevices))
    }

    func testQuickFeatureCodeNotes() {
        let opts = options("*97", [r1])
        XCTAssertEqual(CallRouter.quick("*97", last: nil, options: opts, devices: [r1]),
                       .choose(opts, note: .notANumber))
        XCTAssertEqual(CallRouter.quick("*97", last: .device(registrationId: "r1"), options: opts, devices: [r1]),
                       .choose(opts, note: .notANumber))
    }

    func testChosenDeviceForFeatureCodeIsRefused() {
        let route = CallRouter.chosen("*97", choice: .device(registrationId: "r1"), devices: [r1])
        guard case .choose(_, let note) = route else { return XCTFail("\(route)") }
        XCTAssertEqual(note, .notANumber)
    }

    func testChosenSendsNormalized() {
        let route = CallRouter.chosen("+1 (303) 555-0100", choice: .device(registrationId: "r1"), devices: [r1])
        XCTAssertEqual(route, .onDevice(destination: "+13035550100", device: r1))
    }

    func testChosenOfflineDeviceIsUnavailable() {
        let offline = device("r1", online: false)
        let route = CallRouter.chosen("102", choice: .device(registrationId: "r1"), devices: [offline])
        guard case .choose(_, let note) = route else { return XCTFail("\(route)") }
        XCTAssertEqual(note, .deviceUnavailable)
    }

    func testChosenWatchWhileDisabled() {
        let route = CallRouter.chosen("102", choice: .watch, devices: [r1], watchReason: .watchCallingLater)
        XCTAssertEqual(route, .choose(options("102", [r1]), note: .watchCallingLater))
        XCTAssertEqual(CallRouter.chosen("102", choice: .watch, devices: [r1], watchReason: nil), .onWatch("102"))
    }
}
