import XCTest
import SwiftUI
@testable import AriaSoftphone

final class IPadLayoutTests: XCTestCase {
    // MARK: Dial pad

    func testTransientEmptyGeometryCannotProduceNegativeDialKeys() {
        XCTAssertEqual(DialPadMetrics.fitting(width: -40, height: -80), .base)
        XCTAssertEqual(DialPadMetrics.fitting(width: 320, height: -230, rows: 4), .base)
        XCTAssertEqual(DialPadMetrics.fitting(width: 0, height: 380), .base)
    }

    func testPadGrowsOnALargePhone() {
        // iPhone Pro Max: 440 pt wide, about 600 pt left for the pad.
        let m = DialPadMetrics.fitting(width: 400, height: 600)
        XCTAssertGreaterThan(m.key, DialPadMetrics.baseKey)
        XCTAssertLessThanOrEqual(m.key, DialPadMetrics.maxKeyCompact)
        XCTAssertGreaterThan(m.digitSize, 34)
    }

    func testPadKeepsTheDesignSizeOnABasePhone() {
        // 393 x 852 with the tab bar and header taken out.
        let m = DialPadMetrics.fitting(width: 353, height: 430)
        XCTAssertEqual(m.key, 75, accuracy: 2)
    }

    func testPadStopsAtItsMaximum() {
        XCTAssertEqual(DialPadMetrics.fitting(width: 2000, height: 2000).key, DialPadMetrics.maxKeyCompact)
        XCTAssertEqual(DialPadMetrics.fitting(width: 2000, height: 2000,
                                              maxKey: DialPadMetrics.maxKeyRegular).key,
                       DialPadMetrics.maxKeyRegular)
    }

    func testPadShrinksToFitAndNeverBelowItsFloor() {
        let small = DialPadMetrics.fitting(width: 300, height: 400)
        XCTAssertLessThan(small.key, DialPadMetrics.baseKey)
        XCTAssertGreaterThanOrEqual(small.key, DialPadMetrics.minKey)
        // Room too small for the floor: the pad takes what there is.
        XCTAssertLessThan(DialPadMetrics.fitting(width: 150, height: 150).key, DialPadMetrics.minKey)
    }

    func testPadAlwaysFitsItsRoom() {
        for (w, h) in [(300.0, 330.0), (353.0, 430.0), (400.0, 600.0), (700.0, 500.0), (800.0, 900.0)] {
            let m = DialPadMetrics.fitting(width: w, height: h, maxKey: DialPadMetrics.maxKeyRegular)
            XCTAssertLessThanOrEqual(m.width, w + 1)
            XCTAssertLessThanOrEqual(m.height(), h + 5)
        }
    }

    func testTextSizeScalesThePadWithinItsRoom() {
        let normal = DialPadMetrics.fitting(width: 600, height: 800, typeScale: DialPadMetrics.typeScale(for: .large))
        let big = DialPadMetrics.fitting(width: 600, height: 800, typeScale: DialPadMetrics.typeScale(for: .accessibility3))
        XCTAssertGreaterThan(big.key, normal.key)
        XCTAssertLessThan(DialPadMetrics.typeScale(for: .xSmall), 1)
    }

    func testBaseMetricsAreTheDesignSizes() {
        let m = DialPadMetrics.base
        XCTAssertEqual(m.key, 76)
        XCTAssertEqual(m.gapH, 12, accuracy: 0.01)
        XCTAssertEqual(m.gapV, 14, accuracy: 0.01)
        XCTAssertEqual(m.digitSize, 34, accuracy: 0.01)
        XCTAssertEqual(m.callButton, 72, accuracy: 0.01)
    }

    // MARK: Call screen

    func testCallScreenGoesSideBySideOnlyWhenWideAndShort() {
        XCTAssertTrue(CallView.isSideBySide(CGSize(width: 1180, height: 700)))
        XCTAssertFalse(CallView.isSideBySide(CGSize(width: 820, height: 1180)))   // iPad portrait
        XCTAssertFalse(CallView.isSideBySide(CGSize(width: 440, height: 900)))    // iPhone
        XCTAssertFalse(CallView.isSideBySide(CGSize(width: 320, height: 800)))    // Slide Over
    }

    func testCallScreenUsesTheWholeIPad() {
        // iPad Pro 13-inch upright: caller and controls kept together, centred.
        XCTAssertEqual(CallView.layout(for: CGSize(width: 1032, height: 1376), sizeClass: .regular), .centred)
        // On its side: caller beside the controls.
        XCTAssertEqual(CallView.layout(for: CGSize(width: 1376, height: 1032), sizeClass: .regular), .sideBySide)
        // iPhone and Slide Over keep the column.
        XCTAssertEqual(CallView.layout(for: CGSize(width: 440, height: 956), sizeClass: .compact), .column)
        XCTAssertEqual(CallView.layout(for: CGSize(width: 320, height: 800), sizeClass: .compact), .column)
    }

    func testCallControlsGrowAtRegularWidth() {
        let compact = CallView.Metrics.forSizeClass(.compact), regular = CallView.Metrics.forSizeClass(.regular)
        XCTAssertEqual(compact, .compact)
        XCTAssertEqual(compact.controlCell, ComponentSize.callControlCell)
        XCTAssertEqual(compact.controlCircle, ComponentSize.callControl)
        XCTAssertGreaterThan(regular.controlCell, compact.controlCell)
        XCTAssertGreaterThan(regular.controlCircle, compact.controlCircle)
        XCTAssertGreaterThan(regular.avatar, compact.avatar)
        // The circle still fits its cell, with room for the label beside it.
        XCTAssertLessThan(regular.controlCircle, regular.controlCell)
        XCTAssertEqual(CallView.Metrics.forSizeClass(nil), .compact)
    }

    /// Upright on an iPad, Move to… keeps to the room between the top bar
    /// and the caller, so it never covers the avatar or a long name;
    /// elsewhere it keeps its full size.
    func testMoveToPopoverKeepsAboveTheCallerOnAnUprightIPad() {
        // Plenty of room above the caller: the full height.
        XCTAssertEqual(CallView.moveToPopoverHeight(layout: .centred, callerTop: 600, topBarBottom: 74),
                       MoveToView.popoverHeight)
        // A busy call screen on an 11-inch iPad: the caller starts 267 pt down.
        let busy = CallView.moveToPopoverHeight(layout: .centred, callerTop: 267, topBarBottom: 74)
        XCTAssertLessThan(busy, MoveToView.popoverHeight)
        XCTAssertLessThanOrEqual(74 + CallView.popoverArrowAllowance + busy, 267, "the popover ends above the caller")
        // Never squeezed below a usable list.
        XCTAssertEqual(CallView.moveToPopoverHeight(layout: .centred, callerTop: 120, topBarBottom: 74),
                       MoveToView.minimumPopoverHeight)
        // Not measured yet, or the caller is beside the controls: full height.
        XCTAssertEqual(CallView.moveToPopoverHeight(layout: .centred, callerTop: 0, topBarBottom: 0),
                       MoveToView.popoverHeight)
        XCTAssertEqual(CallView.moveToPopoverHeight(layout: .sideBySide, callerTop: 150, topBarBottom: 74),
                       MoveToView.popoverHeight)
    }

    // MARK: Readable width

    /// Forms and lists keep to a column in a wide iPad pane and change
    /// nothing on an iPhone, in Slide Over or in a narrow Split View.
    func testReadableWidthOnlyNarrowsWidePanes() {
        // Wider than every iPhone (440 pt), Slide Over and a half Split View,
        // so those keep their full width.
        XCTAssertGreaterThan(ReadableWidth.actions, 440)
        XCTAssertGreaterThan(ReadableWidth.content, 507)
        // Narrower than a wide iPad pane beside the sidebar (11-inch landscape).
        XCTAssertLessThan(ReadableWidth.content, 874)
        XCTAssertGreaterThan(ReadableWidth.content, ReadableWidth.actions)
    }

    // MARK: History and Voicemail

    func testListAndDetailSplitOnlyOnAWideRegularPane() {
        // iPad Pro 13-inch: the pane beside the sidebar, upright and on its side.
        XCTAssertTrue(ListDetailLayout.isSplit(width: 772, sizeClass: .regular))
        XCTAssertTrue(ListDetailLayout.isSplit(width: 1116, sizeClass: .regular))
        // A narrower regular pane, an iPhone, Slide Over.
        XCTAssertFalse(ListDetailLayout.isSplit(width: 600, sizeClass: .regular))
        XCTAssertFalse(ListDetailLayout.isSplit(width: 956, sizeClass: .compact))
        XCTAssertFalse(ListDetailLayout.isSplit(width: 320, sizeClass: .compact))
        XCTAssertFalse(ListDetailLayout.isSplit(width: 1000, sizeClass: nil))
    }

    func testListColumnKeepsAPhoneWidthAndLeavesRoomForTheDetail() {
        for width in [ListDetailLayout.minSplitWidth, 772, 1116, 2000] {
            let list = ListDetailLayout.listWidth(for: width)
            XCTAssertGreaterThanOrEqual(list, ListDetailLayout.minListWidth)
            XCTAssertLessThanOrEqual(list, ListDetailLayout.maxListWidth)
            XCTAssertGreaterThanOrEqual(width - list, 320, "the detail keeps room at \(width)")
        }
    }

    func testDetailContentStartsAtTheTopOfItsPane() {
        // Centred, a short detail started halfway down a tall iPad pane.
        XCTAssertEqual(ListDetailLayout.detailAnchor, .top)
    }

    func testDetailShowsTheChosenItemElseTheNewest() {
        XCTAssertEqual(ListDetailLayout.selection(keeping: nil, in: ["new", "old"]), "new")
        XCTAssertEqual(ListDetailLayout.selection(keeping: "old", in: ["new", "old"]), "old")
        // Deleted or filtered out: back to the newest.
        XCTAssertEqual(ListDetailLayout.selection(keeping: "gone", in: ["new", "old"]), "new")
        XCTAssertNil(ListDetailLayout.selection(keeping: "gone", in: [String]()))
    }

    // MARK: Build settings

    func testBundleIsUniversalAndAllowsMultitasking() {
        // The raw plist: `infoDictionary` merges the ~ipad keys away on an iPhone.
        let url = Bundle.main.bundleURL.appendingPathComponent("Info.plist")
        let info = (NSDictionary(contentsOf: url) as? [String: Any]) ?? [:]
        XCTAssertFalse(info.isEmpty)
        XCTAssertNil(info["UIRequiresFullScreen"], "Split View and Slide Over need the app not to require full screen")
        let ipad = info["UISupportedInterfaceOrientations~ipad"] as? [String] ?? []
        XCTAssertEqual(Set(ipad), ["UIInterfaceOrientationPortrait", "UIInterfaceOrientationPortraitUpsideDown",
                                   "UIInterfaceOrientationLandscapeLeft", "UIInterfaceOrientationLandscapeRight"])
        XCTAssertEqual(Set(info["UIDeviceFamily"] as? [Int] ?? []), [1, 2])
    }

    /// iOS moves a sixth tab under "More", which broke the Messages thread
    /// (two back buttons). The iPhone tab bar keeps at most five: Settings
    /// opens from the dialer's gear instead.
    func testTabBarHasAtMostFiveTabsAndNoSettings() {
        XCTAssertEqual(MainTabView.tabBarTabs(hasInbox: true), [.dialer, .history, .contacts, .voicemail, .messages])
        XCTAssertEqual(MainTabView.tabBarTabs(hasInbox: false), [.dialer, .history, .contacts, .voicemail])
        for inbox in [true, false] {
            XCTAssertLessThanOrEqual(MainTabView.tabBarTabs(hasInbox: inbox).count, 5)
            XCTAssertFalse(MainTabView.tabBarTabs(hasInbox: inbox).contains(.settings))
        }
    }

    func testUnavailableServicesAreRemovedFromBothNavigationLayouts() {
        let phone: [AppTab] = [.dialer, .history, .contacts]
        XCTAssertEqual(MainTabView.tabBarTabs(hasInbox: false, hasVoicemail: false), phone)
        XCTAssertEqual(SidebarShell.sections(hasInbox: false, hasVoicemail: false), phone + [.settings])
        XCTAssertEqual(MainTabView.tabBarTabs(hasInbox: true, hasVoicemail: false), phone + [.messages])
        XCTAssertEqual(SidebarShell.sections(hasInbox: true, hasVoicemail: false), phone + [.messages, .settings])
    }

    func testSidebarHasEverySection() {
        let all: [AppTab] = [.dialer, .history, .contacts, .voicemail, .messages, .settings]
        XCTAssertEqual(Set(all.map(\.systemImage)).count, all.count)
        // With an inbox the sidebar lists Messages, as the tab bar does.
        XCTAssertEqual(SidebarShell.sections(hasInbox: true), all)
        XCTAssertEqual(SidebarShell.sections(hasInbox: false), all.filter { $0 != .messages })
    }
}
