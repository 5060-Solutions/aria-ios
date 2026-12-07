import Foundation
import XCTest

final class BoundaryTests: XCTestCase {
    /// The package carries no user-facing strings and nothing app-only.
    func testSourcesStayPortable() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/AriaKit").standardized
        let forbidden = ["String(localized", "import UIKit", "import SwiftUI", "import WatchKit",
                         "FixtureMode", "AccountSettings", "SipEngineManager", "aria_mobile"]
        var offenders: [String] = []
        for case let url as URL in FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)!
        where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            offenders += forbidden.filter(text.contains).map { "\(url.lastPathComponent): \($0)" }
        }
        XCTAssertEqual(offenders, [])
    }
}
