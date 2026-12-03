import XCTest
@testable import AriaSoftphone

final class EncryptionPolicyTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite: String!

    override func setUp() {
        super.setUp()
        suite = "encpolicy-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    func testItIsOffByDefaultAndPersists() {
        XCTAssertFalse(EncryptionPolicy.isRequired(defaults))
        EncryptionPolicy.setRequired(true, defaults)
        XCTAssertTrue(EncryptionPolicy.isRequired(defaults))
    }

    func testOnlyAConnectedPlainCallViolatesIt() {
        XCTAssertTrue(EncryptionPolicy.violates(required: true, state: .connected, encrypted: false))
        XCTAssertTrue(EncryptionPolicy.violates(required: true, state: .onHold, encrypted: false))
        XCTAssertFalse(EncryptionPolicy.violates(required: true, state: .connected, encrypted: true))
        XCTAssertFalse(EncryptionPolicy.violates(required: false, state: .connected, encrypted: false))
        // Before Connected the core says false because nothing is negotiated.
        for state in [CallState.ringing, .connecting, .incoming, .idle, .ended] {
            XCTAssertFalse(EncryptionPolicy.violates(required: true, state: state, encrypted: false), "\(state)")
        }
    }

    private func offer(media: String, extra: [String] = []) -> String {
        (["v=0", "o=- 1 1 IN IP4 192.0.2.1", "s=-", "c=IN IP4 192.0.2.1", "t=0 0", media, "a=rtpmap:0 PCMU/8000"] + extra)
            .joined(separator: "\r\n") + "\r\n"
    }

    func testAnOfferWithSRTPAndTheSupportedSuiteCanBeEncrypted() {
        let sdp = offer(media: "m=audio 4000 RTP/SAVP 0",
                        extra: ["a=crypto:1 AES_CM_128_HMAC_SHA1_80 inline:WVNfX19zZWNyZXRfX19rZXlfX19fMTIzNDU2Nzg5MDEyMzQ1"])
        XCTAssertTrue(EncryptionPolicy.offerCanBeEncrypted(sdp: sdp))
    }

    func testPlainOffersAndUnsupportedSuitesCannot() {
        XCTAssertFalse(EncryptionPolicy.offerCanBeEncrypted(sdp: offer(media: "m=audio 4000 RTP/AVP 0")))
        XCTAssertFalse(EncryptionPolicy.offerCanBeEncrypted(sdp: offer(
            media: "m=audio 4000 RTP/SAVP 0", extra: ["a=crypto:1 AES_256_CM_HMAC_SHA1_80 inline:abc"])))
        XCTAssertFalse(EncryptionPolicy.offerCanBeEncrypted(sdp: offer(media: "m=audio 4000 RTP/SAVP 0")), "no crypto line")
        XCTAssertFalse(EncryptionPolicy.offerCanBeEncrypted(sdp: ""))
    }

    func testACryptoLineOnAnotherSectionDoesNotCount() {
        let sdp = ["v=0", "m=audio 4000 RTP/SAVP 0", "m=video 4002 RTP/SAVP 96",
                   "a=crypto:1 AES_CM_128_HMAC_SHA1_80 inline:abc"].joined(separator: "\n")
        XCTAssertFalse(EncryptionPolicy.offerCanBeEncrypted(sdp: sdp))
    }
}
