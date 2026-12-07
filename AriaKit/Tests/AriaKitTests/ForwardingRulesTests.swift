import XCTest
@testable import AriaKit

final class ForwardingRulesTests: XCTestCase {
    private func forward(destination: String, enabled: Bool = false) -> PbxApiClient.CallForward {
        PbxApiClient.CallForward(id: "f1", forwardType: .busy, destination: destination,
                                 ringTimeoutSecs: 20, enabled: enabled)
    }

    func testOrder() { XCTAssertEqual(ForwardingRules.order, [.unconditional, .busy, .noAnswer]) }

    func testDefaults() {
        XCTAssertEqual(ForwardingRules.defaultRingTimeoutSecs, 20)
        XCTAssertEqual(ForwardingRules.ringTimeoutRange, 5...300)
    }

    func testEnablingWithoutDestinationNeedsOne() {
        XCTAssertTrue(ForwardingRules.needsDestination(existing: nil, enabling: true))
        XCTAssertTrue(ForwardingRules.needsDestination(existing: forward(destination: " "), enabling: true))
    }

    func testEnablingExistingDoesNot() {
        XCTAssertFalse(ForwardingRules.needsDestination(existing: forward(destination: "+13035550100"), enabling: true))
    }

    func testDisablingNeverNeedsOne() {
        XCTAssertFalse(ForwardingRules.needsDestination(existing: nil, enabling: false))
    }

    func testEmergencyDestinationRefused() {
        XCTAssertEqual(ForwardingRules.destinationProblem("911"), .emergency)
        XCTAssertEqual(ForwardingRules.destinationProblem("tel:112"), .emergency)
        XCTAssertEqual(ForwardingRules.destinationProblem("  "), .empty)
        XCTAssertNil(ForwardingRules.destinationProblem("+13035550100"))
    }

    func testSuggestionsAreDialableNonEmergencyAndUnique() {
        func recent(_ id: String, _ dialable: String?) -> RecentCall {
            RecentCall(id: id, name: nil, number: dialable ?? "", dialable: dialable,
                       outbound: true, missed: false, startedAt: Date())
        }
        let list = [recent("1", "+13035550100"), recent("2", nil), recent("3", "911"),
                    recent("4", "102"), recent("5", "+13035550100")]
        XCTAssertEqual(ForwardingRules.suggestions(from: list), ["+13035550100", "102"])
    }
}
