/// How the watch identifies itself to the PBX.
enum WatchPlatform {
    /// `platform` on `POST /api/v1/devices/register`. The one value: there is
    /// no fallback to "ios" while the PBX still refuses it.
    static let platform = "watchos"
    static let deviceName = "Apple Watch (Aria)"
}
