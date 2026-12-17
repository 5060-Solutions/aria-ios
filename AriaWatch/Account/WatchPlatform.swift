import AriaKit

/// How the watch identifies itself to the PBX.
enum WatchPlatform {
    /// `platform` on `POST /api/v1/devices/register`. The one value: there is
    /// no fallback to "ios" while the PBX still refuses it.
    static let platform = "watchos"
    /// `device_name` on the same call: the watch's marketing model ("Apple
    /// Watch Ultra 2"), the family word when the identifier is unknown. Never
    /// the name the person gave the watch.
    static var deviceName: String { DeviceReport.currentModel(fallback: .appleWatch) }
    /// `app_version` on the same call.
    static var appVersion: String? { DeviceReport.appVersion() }
}
