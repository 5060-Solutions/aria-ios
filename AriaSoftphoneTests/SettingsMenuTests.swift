import XCTest
@testable import AriaSoftphone

final class SettingsMenuTests: XCTestCase {
    private let full = SettingsMenu(hasAccount: true, canEditPhoto: true, hasWatch: true,
                                    hasHold: true, hasTranscription: true)

    func testBlankQueryListsAvailableGroupsInMenuOrder() {
        XCTAssertEqual(full.results(for: " \n ").map(\.id),
                       [.account, .calling, .audio, .watch, .security, .appearance, .advanced, .about])
        let signedOut = SettingsMenu(hasAccount: false, canEditPhoto: true, hasWatch: true,
                                     hasHold: true, hasTranscription: false)
        XCTAssertEqual(signedOut.results(for: "").map(\.id), [.account, .security, .appearance, .about])
        for term in ["Opus", "DND", "SRTP", "TLS", String(localized: "Sign Out"), String(localized: "Your Photo")] {
            XCTAssertTrue(signedOut.results(for: term).isEmpty, term)
        }
        XCTAssertEqual(signedOut.results(for: "QR").map(\.id), [.account])
    }

    func testUnavailableFeaturesAreNotSearchable() {
        let basic = SettingsMenu(hasAccount: true, canEditPhoto: false, hasWatch: false,
                                 hasHold: false, hasTranscription: false)
        for term in ["Apple Watch", String(localized: "Models"), String(localized: "Hold for me"),
                     String(localized: "Your Photo")] {
            XCTAssertTrue(basic.results(for: term).isEmpty, term)
            XCTAssertFalse(full.results(for: term).isEmpty, term)
        }
    }

    func testSearchResolvesToTheRequestedSectionOrScreen() {
        for term in ["  oPuS  ", "G.722", "g722", "g711 pcmu", "PCMA", "G729"] {
            XCTAssertEqual(full.results(for: term).map(\.route), [.init(page: .advanced, target: .codecs)], term)
        }
        XCTAssertEqual(full.results(for: "Bluetooth").first?.route.target, .handoff)
        XCTAssertEqual(full.results(for: "francais").first?.route.target, .language)
        XCTAssertEqual(full.results(for: "DND").first?.id, .calling)
        XCTAssertEqual(full.results(for: "SRTP").first?.id, .security)
        XCTAssertEqual(full.results(for: String(localized: "Models")).first?.route.target, .transcription)
        XCTAssertTrue(full.results(for: "DND Bluetooth").isEmpty)
        XCTAssertTrue(full.results(for: "someone@example.org").isEmpty)
    }
}
