import SwiftUI

/// How wide a screen's forms and lists grow. On an iPhone, in Slide Over or
/// in a narrow Split View the screen is narrower than the column and nothing
/// changes; in a wide iPad pane the rows keep to a centered column instead of
/// stretching across it, so a switch or a chevron stays next to its label and
/// a full-width button stays button-sized. Decided by the width the app is
/// given, never by the device.
enum ReadableWidth {
    /// Settings, forms and lists: about the width of a Settings pane on an
    /// iPad, margins included.
    static let content: CGFloat = 680
    /// A few large buttons under a title (onboarding): narrower, so a
    /// full-width button stays a button rather than a bar across the screen.
    static let actions: CGFloat = 480
}

extension View {
    /// Caps this view (scroll content, a list, a page of a flow) at
    /// `column`, centered in the space it is offered. A no-op wherever that
    /// space is narrower than the column, as it is on every iPhone.
    func readableWidth(_ column: CGFloat = ReadableWidth.content) -> some View {
        frame(maxWidth: column).frame(maxWidth: .infinity)
    }
}
