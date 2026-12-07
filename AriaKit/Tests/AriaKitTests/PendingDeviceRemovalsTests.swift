import Foundation
import XCTest
@testable import AriaKit

final class PendingDeviceRemovalsTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite = ""
    private let account = AccountIdentity(apiUrl: "https://api.example.com", tenantDomain: "acme.example.com",
                                          extensionNumber: "1001")

    override func setUp() {
        super.setUp()
        suite = "PendingDeviceRemovalsTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    func testEntriesSurviveANewStoreOverTheSameDefaults() {
        PendingDeviceRemovals(defaults: defaults, key: "k").add(.init(deviceId: "d1", account: account))
        XCTAssertEqual(PendingDeviceRemovals(defaults: defaults, key: "k").entries,
                       [.init(deviceId: "d1", account: account)])
    }

    func testAddingTheSameDeviceReplacesIt() {
        let store = PendingDeviceRemovals(defaults: defaults, key: "k")
        let other = AccountIdentity(apiUrl: "https://b.example.com", tenantDomain: "b", extensionNumber: "2")
        store.add(.init(deviceId: "d1", account: account))
        store.add(.init(deviceId: "d1", account: other))
        XCTAssertEqual(store.entries, [.init(deviceId: "d1", account: other)])
    }

    func testRemoveAndPrune() {
        let store = PendingDeviceRemovals(defaults: defaults, key: "k")
        store.add(.init(deviceId: "d1", account: account))
        store.add(.init(deviceId: "d2", account: account))
        store.remove(deviceId: "d1")
        XCTAssertEqual(store.entries.map(\.deviceId), ["d2"])
        store.prune { _ in false }
        XCTAssertTrue(store.entries.isEmpty)
    }

    func testTheStoredBytesHoldNoSecret() throws {
        let store = PendingDeviceRemovals(defaults: defaults, key: "k")
        store.add(.init(deviceId: "d1", account: account))
        let json = String(decoding: try XCTUnwrap(defaults.data(forKey: "k")), as: UTF8.self)
        XCTAssertFalse(json.lowercased().contains("jwt"))
        XCTAssertFalse(json.lowercased().contains("password"))
    }
}
