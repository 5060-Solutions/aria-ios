import Foundation

/// The canned replies for texts and chat.
enum QuickReplyChoices {
    /// These are sent as the text itself, so they stay inside GSM-7 (one
    /// segment up to 160 characters): a straight apostrophe, no "í", "ô" or
    /// curly quotes, which would turn the whole text into UCS-2 (70 per segment).
    static var all: [String] {
        [String(localized: "On my way"), String(localized: "Call you back soon"),
         String(localized: "Can't talk now, text me"), String(localized: "Yes"), String(localized: "No"),
         String(localized: "Thanks!")]
    }
}
