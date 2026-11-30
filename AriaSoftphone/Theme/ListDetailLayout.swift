import SwiftUI

/// History and Voicemail at regular width: the list on the left and the
/// chosen item beside it, as Mail and Phone do on an iPad. Compact width (an
/// iPhone, Slide Over, a narrow Split View) keeps the single list. Pure, so
/// tests can hold the decisions.
enum ListDetailLayout {
    /// The narrowest pane that is split (the detail keeps 320 pt beside the
    /// narrowest list); below it the list takes it all.
    static let minSplitWidth: CGFloat = 700
    /// The list column's width range: about an iPhone's width at least, so
    /// a row's name, time and buttons fit as they do there.
    static let minListWidth: CGFloat = 380
    static let maxListWidth: CGFloat = 440
    /// The widest the detail's content grows, centred in its pane.
    static let detailMaxWidth: CGFloat = 560
    /// Where the detail's content sits in its pane when it is shorter than
    /// the pane: at the top, under the title, as Mail and Phone do. Centred,
    /// it started halfway down a tall iPad pane with nothing above it.
    static let detailAnchor: UnitPoint = .top

    /// Whether a pane `width` wide, in `sizeClass`, shows list and detail
    /// side by side.
    static func isSplit(width: CGFloat, sizeClass: UserInterfaceSizeClass?) -> Bool {
        sizeClass == .regular && width >= minSplitWidth
    }

    /// The list column's width in a split pane `width` wide: about 45 %,
    /// within its range.
    static func listWidth(for width: CGFloat) -> CGFloat {
        min(max(width * 0.45, minListWidth), maxListWidth)
    }

    /// The item the detail shows: the current one while it is still in the
    /// list, else the newest (the first); nil for an empty list.
    static func selection<ID: Equatable>(keeping current: ID?, in ids: [ID]) -> ID? {
        if let current, ids.contains(current) { return current }
        return ids.first
    }
}
