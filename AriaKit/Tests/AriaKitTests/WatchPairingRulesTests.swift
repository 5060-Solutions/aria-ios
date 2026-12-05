import XCTest
@testable import AriaKit

func payload(
    version: Int = 1,
    generation: Int64 = 1,
    apiUrl: String = "https://pbx.example.com",
    tenant: String = "acme.example.com",
    ext: String = "101",
    password: String = "s3cret-pw-Q9",
    sipDomain: String = "sip.example.com",
    sipRegistrar: String? = nil,
    transport: String = "tls"
) -> WatchAccountPayload {
    WatchAccountPayload(
        version: version, generation: generation, apiUrl: apiUrl, tenantDomain: tenant,
        extensionNumber: ext, sipPassword: password, sipDomain: sipDomain,
        sipRegistrar: sipRegistrar, sipTransport: transport, sipPort: 5061,
        displayName: "Alex", voicemailNumber: "*97")
}

final class WatchPairingRulesTests: XCTestCase {
    func testGenerationAfterReinstall() { XCTAssertEqual(WatchPairingRules.nextGeneration(previous: 0, nowMillis: 1_700_000_000_000), 1_700_000_000_000) }
    func testGenerationWhenClockGoesBack() { XCTAssertEqual(WatchPairingRules.nextGeneration(previous: 500, nowMillis: 400), 501) }
    func testLatePairAfterUnpairIsRejected() { XCTAssertFalse(WatchPairingRules.accept(payload(generation: 10), lastUnpairedGeneration: 10)) }
    func testNewerPairIsAccepted() { XCTAssertTrue(WatchPairingRules.accept(payload(generation: 11), lastUnpairedGeneration: 10)) }
    func testPairOlderThanTheHeldOneIsRejected() { XCTAssertFalse(WatchPairingRules.accept(payload(generation: 19), lastUnpairedGeneration: 0, heldGeneration: 20)) }
    func testPairEqualToTheHeldOneIsRejected() { XCTAssertFalse(WatchPairingRules.accept(payload(generation: 20), lastUnpairedGeneration: 0, heldGeneration: 20)) }
    func testPairNewerThanTheHeldOneIsAccepted() { XCTAssertTrue(WatchPairingRules.accept(payload(generation: 21), lastUnpairedGeneration: 0, heldGeneration: 20)) }
    func testUnknownVersionIsRejected() { XCTAssertFalse(WatchPairingRules.accept(payload(version: 2), lastUnpairedGeneration: 0)) }
    func testOlderUnpairDoesNotWipeNewerPairing() { XCTAssertFalse(WatchPairingRules.mustWipe(.init(generation: 9, paired: false), heldGeneration: 10)) }
    func testUnpairWipes() { XCTAssertTrue(WatchPairingRules.mustWipe(.init(generation: 10, paired: false), heldGeneration: 10)) }
    func testUnpairWipesWhenNothingHeld() { XCTAssertTrue(WatchPairingRules.mustWipe(.init(generation: 1, paired: false), heldGeneration: nil)) }
    func testPairedStateNeverWipes() { XCTAssertFalse(WatchPairingRules.mustWipe(.init(generation: 20, paired: true), heldGeneration: 10)) }
    func testAnotherAccountWipesFirst() { XCTAssertTrue(WatchPairingRules.needsWipeBefore(payload(ext: "102"), held: payload(ext: "101"))) }
    func testSameAccountDoesNotWipe() { XCTAssertFalse(WatchPairingRules.needsWipeBefore(payload(generation: 2), held: payload(generation: 1))) }
    func testNothingHeldDoesNotWipe() { XCTAssertFalse(WatchPairingRules.needsWipeBefore(payload(), held: nil)) }
}
