import AriaKit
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

    /// Quick replies are sent as texts: in every language each one fits one
    /// SMS segment, even as UCS-2 with accents and curly apostrophes.
    func testQuickRepliesFitOneSegmentInEveryLanguage() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../AriaWatch/Resources/Localizable.xcstrings").standardized
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        let strings = root?["strings"] as? [String: Any] ?? [:]
        for key in QuickReplyChoices.all {
            XCTAssertEqual(SmsSegments(key).segments, 1, key)
            let localizations = (strings[key] as? [String: Any])?["localizations"] as? [String: Any]
            for language in ["de", "es", "fr"] {
                let unit = (localizations?[language] as? [String: Any])?["stringUnit"] as? [String: Any]
                let value = try XCTUnwrap(unit?["value"] as? String, "\(key) has no \(language) value")
                XCTAssertEqual(SmsSegments(value).segments, 1, "\(language): \(value)")
            }
        }
    }

    private func watchCatalogValues(_ language: String) throws -> [String: [String]] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../AriaWatch/Resources/Localizable.xcstrings").standardized
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        let strings = root?["strings"] as? [String: Any] ?? [:]
        var values: [String: [String]] = [:]
        for (key, entry) in strings {
            let loc = ((entry as? [String: Any])?["localizations"] as? [String: Any])?[language] as? [String: Any]
            var units = [loc?["stringUnit"] as? [String: Any]].compactMap { $0 }
            let forms = (loc?["variations"] as? [String: Any])?["plural"] as? [String: Any] ?? [:]
            units += forms.values.compactMap { ($0 as? [String: Any])?["stringUnit"] as? [String: Any] }
            values[key] = units.compactMap { $0["value"] as? String }
        }
        return values
    }

    /// French: curly apostrophes, and a no-break space before ? ! ; and :
    /// (narrow before ? ! ;), never a plain space or none.
    func testFrenchTypography() throws {
        let badSpace = try NSRegularExpression(pattern: "(^|[^\u{202F}])[?!;]|(^|[^\u{00A0}]):(?!//)")
        for (key, values) in try watchCatalogValues("fr") {
            for value in values {
                XCTAssertFalse(value.contains("'"), "\(key): straight apostrophe in \(value)")
                let range = NSRange(value.startIndex..., in: value)
                XCTAssertNil(badSpace.firstMatch(in: value, range: range), "\(key): spacing in \(value)")
            }
        }
    }

    /// Translations the ledger corrected.
    func testCorrectedTranslations() throws {
        let de = try watchCatalogValues("de"), es = try watchCatalogValues("es"), fr = try watchCatalogValues("fr")
        XCTAssertEqual(de["Talk on"], ["Telefonieren über"])
        XCTAssertEqual(es["Talk on"], ["Hablar desde"])
        XCTAssertEqual(fr["Talk on"], ["Prendre l\u{2019}appel sur"])
        XCTAssertEqual(fr["Calling your %@…"], ["Appel vers votre %@…"])
        XCTAssertEqual(es["Yes"], ["Sí"])
        XCTAssertEqual(es["Can't talk now, text me"], ["No puedo hablar ahora, escríbeme"])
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
