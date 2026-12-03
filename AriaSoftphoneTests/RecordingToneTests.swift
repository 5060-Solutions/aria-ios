import XCTest
@testable import AriaSoftphone

final class RecordingToneTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite: String!

    override func setUp() {
        super.setUp()
        suite = "tone-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    func testItIsOffByDefault() {
        XCTAssertNil(RecordingTone.current(defaults))
    }

    func testOnPlaysOnceUnlessARepeatIsChosen() {
        defaults.set(true, forKey: RecordingTone.enabledKey)
        XCTAssertEqual(RecordingTone.current(defaults)?.repeatSecs, 0)
        defaults.set(30, forKey: RecordingTone.repeatKey)
        XCTAssertEqual(RecordingTone.current(defaults)?.repeatSecs, 30)
    }

    func testAnUnknownRepeatFallsBackToOnce() {
        defaults.set(true, forKey: RecordingTone.enabledKey)
        defaults.set(7, forKey: RecordingTone.repeatKey)
        XCTAssertEqual(RecordingTone.current(defaults)?.repeatSecs, 0)
    }

    func testTheRepeatChoicesAreTheDesktopsOnes() {
        XCTAssertEqual(RecordingTone.Repeat.allCases.map(\.rawValue), [0, 15, 30, 60])
    }

    func testTurningTheSettingOffStopsTheToneWhateverTheRepeat() {
        defaults.set(false, forKey: RecordingTone.enabledKey)
        defaults.set(60, forKey: RecordingTone.repeatKey)
        XCTAssertNil(RecordingTone.current(defaults))
    }
}
