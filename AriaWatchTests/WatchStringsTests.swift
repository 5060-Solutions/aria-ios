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
                var unit = loc?["stringUnit"] as? [String: Any]
                // A plural string: every form must be translated; "other" stands for the value.
                if let forms = (loc?["variations"] as? [String: Any])?["plural"] as? [String: Any] {
                    let units = forms.values.compactMap { ($0 as? [String: Any])?["stringUnit"] as? [String: Any] }
                    let allTranslated = !units.isEmpty && units.count == forms.count
                        && units.allSatisfy { $0["state"] as? String == "translated" && !(($0["value"] as? String) ?? "").isEmpty }
                    unit = (forms["other"] as? [String: Any])?["stringUnit"] as? [String: Any]
                    if !allTranslated { unit?["state"] = "needs_review" }
                }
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

    func testCatalogCheckReadsPluralForms() throws {
        func catalog(fr: String) -> String {
            """
            {"sourceLanguage":"en","version":"1.0","strings":{"%lld new":{"localizations":{
            "de":{"variations":{"plural":{"one":{"stringUnit":{"state":"translated","value":"%lld neu"}},
              "other":{"stringUnit":{"state":"translated","value":"%lld neu"}}}}},
            "es":{"stringUnit":{"state":"translated","value":"%lld nuevo"}},
            "fr":{"variations":{"plural":{"one":{"stringUnit":{"state":"translated","value":"%lld nouveau"}},
              "other":{"stringUnit":{"state":"\(fr)","value":"%lld nouveaux"}}}}}}}}}
            """
        }
        func problems(_ json: String) throws -> [String] {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).xcstrings")
            try json.write(to: url, atomically: true, encoding: .utf8)
            defer { try? FileManager.default.removeItem(at: url) }
            return try CatalogCheck.problems(catalogAt: url)
        }
        XCTAssertEqual(try problems(catalog(fr: "translated")), [])
        XCTAssertEqual(try problems(catalog(fr: "new")).count, 1)
    }

    func testBundleIsTheWatchApp() {
        XCTAssertEqual(Bundle.main.bundleIdentifier, "com.solutions5060.aria.ios.watchkitapp")
        XCTAssertEqual(Bundle.main.infoDictionary?["WKCompanionAppBundleIdentifier"] as? String,
                       "com.solutions5060.aria.ios")
    }
}
