import Foundation

/// The canned replies for texts and chat.
enum QuickReplyChoices {
    /// These are sent as the text itself. Every one, in every language, is
    /// under 70 characters, so even a UCS-2 text (accents, curly apostrophes)
    /// stays one segment: the translations use their proper accents and
    /// punctuation.
    static var all: [String] {
        [String(localized: "On my way"), String(localized: "Call you back soon"),
         String(localized: "Can't talk now, text me"), String(localized: "Yes"), String(localized: "No"),
         String(localized: "Thanks!")]
    }
}
