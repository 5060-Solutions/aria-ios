import XCTest

final class WatchEmbeddingTests: XCTestCase {
    func testWatchAppIsEmbedded() {
        let watch = Bundle.main.bundleURL.appendingPathComponent("Watch/AriaWatch.app/Info.plist")
        XCTAssertTrue(FileManager.default.fileExists(atPath: watch.path))
    }
}
