import XCTest
@testable import AriaKit

func device(_ id: String, label: String? = nil, online: Bool = true, canPlaceCalls: Bool = true) -> UserDevice {
    UserDevice(registrationId: id, label: label, userAgent: nil, transport: "tls",
               online: online, canPlaceCalls: canPlaceCalls)
}

final class TalkOnOptionsTests: XCTestCase {
    func testWatchFirstThenDevices() {
        let options = TalkOnOptions.build(
            destination: "102", watchReason: .watchCallingLater,
            devices: [device("iphone", label: "iPhone"), device("desk", label: "Desk")])
        XCTAssertEqual(options, [
            TalkOnOption(target: .watch, label: nil, enabled: false, reason: .watchCallingLater),
            TalkOnOption(target: .device(registrationId: "iphone"), label: "iPhone", enabled: true, reason: nil),
            TalkOnOption(target: .device(registrationId: "desk"), label: "Desk", enabled: true, reason: nil),
        ])
    }

    func testWatchEnabledWithoutReason() {
        let options = TalkOnOptions.build(destination: "102", watchReason: nil, devices: [])
        XCTAssertEqual(options, [TalkOnOption(target: .watch, label: nil, enabled: true, reason: nil)])
    }

    func testOfflineAndNonCallingDevicesLeftOut() {
        let options = TalkOnOptions.build(
            destination: "102", watchReason: .watchCallingLater,
            devices: [device("off", online: false), device("mute", canPlaceCalls: false), device("ok")])
        XCTAssertEqual(options.map(\.target), [.watch, .device(registrationId: "ok")])
    }

    func testFeatureCodeDisablesDevices() {
        let options = TalkOnOptions.build(
            destination: "*97", watchReason: .watchCallingLater, devices: [device("a"), device("b")])
        XCTAssertEqual(options.count, 3)
        for option in options.dropFirst() {
            XCTAssertFalse(option.enabled)
            XCTAssertEqual(option.reason, .notANumber)
        }
    }

    func testNoDevicesStillListsWatch() {
        let options = TalkOnOptions.build(destination: "102", watchReason: .watchCallingLater, devices: [])
        XCTAssertEqual(options.map(\.target), [.watch])
    }
}
