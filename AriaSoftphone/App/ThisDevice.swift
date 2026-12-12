import UIKit

/// What this device is called in copy ("on your iPhone", "this iPad"), so an
/// iPad never reads "iPhone". German, Spanish and French use the same article
/// for both ("dieses", "este", "cet"), so one translation fits either.
enum ThisDevice {
    /// The model as the system names it: "iPhone" or "iPad".
    @MainActor static var model: String { UIDevice.current.localizedModel }

    /// The SF Symbol of the device itself.
    @MainActor static var symbol: String { UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone" }
}
