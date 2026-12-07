import AriaKit
import Foundation
import WatchKit

/// Emergency numbers go to the system dialer, never to the PBX: a call placed
/// on another device carries no reliable location for the person at the watch.
enum EmergencyHandoff {
    /// Opens the `tel:` URL. Replaced in tests, which must never dial.
    static var openURL: (URL) -> Void = { url in
        WKApplication.shared().openSystemURL(url)
    }

    /// Hand `dial` to the system dialer. Returns false (and opens nothing) if
    /// it is not an emergency number.
    @discardableResult
    static func open(_ dial: String) -> Bool {
        guard EmergencyNumbers.isEmergency(dial), let url = EmergencyNumbers.telURL(for: dial) else { return false }
        openURL(url)
        return true
    }
}
