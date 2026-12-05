import XCTest
@testable import AriaWatch

/// Checks a string catalog: every key has a translated de, es and fr value,
/// and no English value uses a British spelling.
struct CatalogCheck {
    static let britishSpelling = try! NSRegularExpression(
        pattern: "\\b\\w*(colour|favour|honour|behaviour|centre|licence|organis|recognis|analys|cancelled|travelled)\\w*\\b",
        options: [.caseInsensitive])

    static func problems(catalogAt url: URL) throws -> [String] {
        let data = try Data(contentsOf: url)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let strings = root["strings"] as? [String: Any] else {
            return ["\(url.lastPathComponent): not a string catalog"]
        }
        var found: [String] = []
        for key in strings.keys.sorted() {
            let entry = strings[key] as? [String: Any] ?? [:]
            if entry["shouldTranslate"] as? Bool == false { continue }
            let localizations = entry["localizations"] as? [String: Any] ?? [:]
            func unit(_ language: String) -> (state: String?, value: String?) {
                let loc = localizations[language] as? [String: Any]
                let unit = loc?["stringUnit"] as? [String: Any]
                return (unit?["state"] as? String, unit?["value"] as? String)
            }
            let english = unit("en").value ?? key
            let range = NSRange(english.startIndex..., in: english)
            if britishSpelling.firstMatch(in: english, range: range) != nil {
                found.append("\"\(key)\": British spelling in the English value")
            }
            for language in ["de", "es", "fr"] {
                let translation = unit(language)
                if translation.state != "translated" || (translation.value ?? "").isEmpty {
                    found.append("\"\(key)\": no translated \(language) value")
                }
            }
        }
        return found
    }
}

final class WatchStringsTests: XCTestCase {
    func testWatchCatalogIsTranslatedAndAmerican() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../AriaWatch/Resources/Localizable.xcstrings").standardized
        XCTAssertEqual(try CatalogCheck.problems(catalogAt: url), [])
    }

    func testCatalogCheckCatchesBritishAndMissing() throws {
        let catalog = """
        {"sourceLanguage":"en","version":"1.0","strings":{"Colour":{"localizations":{
        "de":{"stringUnit":{"state":"translated","value":"Farbe"}},
        "es":{"stringUnit":{"state":"translated","value":"Color"}}}}}}
        """
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(UUID().uuidString).xcstrings")
        try catalog.write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(try CatalogCheck.problems(catalogAt: url).count, 2)
    }

    func testBundleIsTheWatchApp() {
        XCTAssertEqual(Bundle.main.bundleIdentifier, "com.solutions5060.aria.ios.watchkitapp")
        XCTAssertEqual(Bundle.main.infoDictionary?["WKCompanionAppBundleIdentifier"] as? String,
                       "com.solutions5060.aria.ios")
    }
}
