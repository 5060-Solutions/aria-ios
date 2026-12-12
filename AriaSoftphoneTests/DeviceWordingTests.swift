import UIKit
import XCTest
@testable import AriaSoftphone

/// Copy names the device it runs on: an iPad never reads "this iPhone".
final class DeviceWordingTests: XCTestCase {
    /// The only strings that may say "iPhone": an Apple Watch pairs with an
    /// iPhone alone, and the watch section is hidden on an iPad.
    private static let watchOnly: Set<String> = [
        "Install Aria from the Watch app on your iPhone.",
        "Install it from the Watch app on your iPhone.",
    ]

    /// The strings that name the device, and so carry it as `%@`.
    private static let deviceStrings = [
        "Your business phone line, on your %@.",
        "Aria will ask for these next. Each one stays on this %@.",
        "Calls are transcribed on this %@. Nothing is uploaded.",
        "Call history and recordings saved with a key this %@ no longer has can't be opened. They are set aside, not deleted, and Aria starts a new history.",
        "Recordings you make during calls appear here. They stay on this %@.",
        "Calls can reach this %@.",
        "Incoming calls may not reach this %@.",
    ]

    private func catalog() throws -> [String: Any] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../AriaSoftphone/Resources/Localizable.xcstrings").standardized
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        return try XCTUnwrap(root["strings"] as? [String: Any])
    }

    private func values(_ entry: Any?) -> [String: String] {
        let localizations = (entry as? [String: Any])?["localizations"] as? [String: Any] ?? [:]
        return localizations.compactMapValues { (($0 as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String }
    }

    func testNoStringSaysIPhoneExceptTheWatchOnes() throws {
        for (key, entry) in try catalog() where !Self.watchOnly.contains(key) {
            XCTAssertFalse(key.contains("iPhone"), "\(key): name the device with ThisDevice.model")
            for (language, value) in values(entry) {
                XCTAssertFalse(value.contains("iPhone"), "\(key) \(language): \(value)")
            }
        }
    }

    /// Each device string keeps its German, Spanish and French translations,
    /// each with the device in it once, and none under the wrong language.
    func testDeviceStringsAreTranslatedWithTheDeviceInThem() throws {
        let strings = try catalog()
        let notGerman = CharacterSet(charactersIn: "áéíóúñ¿¡")
        let notSpanish = CharacterSet(charactersIn: "äöüß„“")
        for key in Self.deviceStrings {
            let translated = values(strings[key])
            for language in ["de", "es", "fr"] {
                let value = try XCTUnwrap(translated[language], "\(key) \(language)")
                XCTAssertEqual(value.components(separatedBy: "%@").count, 2, "\(key) \(language): \(value)")
            }
            XCTAssertNil(translated["de"]?.rangeOfCharacter(from: notGerman), "\(key): de looks Spanish")
            XCTAssertNil(translated["es"]?.rangeOfCharacter(from: notSpanish), "\(key): es looks German")
        }
    }

    func testTheConnectionDetailNamesTheDevice() {
        XCTAssertEqual(ConnectionSheet.detail(for: .registered, device: "iPad"), "Calls can reach this iPad.")
        XCTAssertEqual(ConnectionSheet.detail(for: .error("x"), device: "iPad"),
                       "Incoming calls may not reach this iPad.")
        XCTAssertEqual(ConnectionSheet.detail(for: .registered, device: "iPhone"), "Calls can reach this iPhone.")
    }

    @MainActor
    func testThisDeviceIsTheModelThisRunsOn() {
        XCTAssertEqual(ThisDevice.model, UIDevice.current.localizedModel)
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        XCTAssertEqual(ThisDevice.model, isPad ? "iPad" : "iPhone")
        XCTAssertEqual(ThisDevice.symbol, isPad ? "ipad" : "iphone")
    }
}
