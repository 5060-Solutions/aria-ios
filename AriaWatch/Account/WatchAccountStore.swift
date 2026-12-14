import AriaKit
import Foundation

/// The account the iPhone handed this watch, and the watch's own PBX session.
///
/// The SIP password and the JWT live in the watch's Keychain under the same
/// keys the iPhone app uses (each device has its own Keychain). Everything
/// else is in UserDefaults; the account JSON there never holds the password.
final class WatchAccountStore {
    private enum Key {
        static let account = "watch.account"
        static let extensionId = "watch.extensionId"
        static let tenantId = "watch.tenantId"
        static let pbxDeviceId = "watch.pbxDeviceId"
        static let heldGeneration = "watch.heldGeneration"
        static let lastUnpairedGeneration = "watch.lastUnpairedGeneration"
        static let needsPairing = "watch.needsPairing"
        static let deviceRegistrationRefused = "watch.deviceRegistrationRefused"
        static let recentOutcomes = "watch.recentOutcomes"
    }

    /// `WatchAccountPayload` without the password.
    private struct StoredAccount: Codable {
        let version: Int
        let generation: Int64
        let apiUrl: String
        let tenantDomain: String
        let extensionNumber: String
        let sipDomain: String
        let sipRegistrar: String?
        let sipTransport: String
        let sipPort: Int
        let displayName: String
        let voicemailNumber: String?
    }

    private let defaults: UserDefaults
    /// Device removals the PBX has not confirmed: the device id and who the
    /// account is, never a secret. Dropped by `wipe()`: once the account is
    /// gone, the iPhone is the one that retries.
    let pendingRemovals: PendingDeviceRemovals
    private let glance: GlanceStore
    /// Where voicemail audio is downloaded (`voicemail-<id>.<ext>`).
    private let temporaryDirectory: URL

    init(defaults: UserDefaults = .standard, glance: GlanceStore = .shared,
         temporaryDirectory: URL = FileManager.default.temporaryDirectory) {
        self.defaults = defaults
        self.pendingRemovals = PendingDeviceRemovals(defaults: defaults, key: "watch.pendingRemovals")
        self.glance = glance
        self.temporaryDirectory = temporaryDirectory
    }

    func save(_ payload: WatchAccountPayload) {
        KeychainStore.set(payload.sipPassword, forKey: KeychainStore.sipPasswordKey)
        let stored = StoredAccount(
            version: payload.version, generation: payload.generation, apiUrl: payload.apiUrl,
            tenantDomain: payload.tenantDomain, extensionNumber: payload.extensionNumber,
            sipDomain: payload.sipDomain, sipRegistrar: payload.sipRegistrar,
            sipTransport: payload.sipTransport, sipPort: payload.sipPort,
            displayName: payload.displayName, voicemailNumber: payload.voicemailNumber)
        defaults.set(try? JSONEncoder().encode(stored), forKey: Key.account)
    }

    /// Nil without a stored password.
    var account: WatchAccountPayload? {
        guard let password = KeychainStore.get(KeychainStore.sipPasswordKey), !password.isEmpty else { return nil }
        return storedAccount(password: password)
    }

    /// The stored account with an empty password: who the watch last held,
    /// even after a refused re-login removed the password. Only for telling
    /// accounts apart.
    var heldIdentity: WatchAccountPayload? {
        storedAccount(password: "")
    }

    private func storedAccount(password: String) -> WatchAccountPayload? {
        guard let data = defaults.data(forKey: Key.account),
              let stored = try? JSONDecoder().decode(StoredAccount.self, from: data)
        else { return nil }
        return WatchAccountPayload(
            version: stored.version, generation: stored.generation, apiUrl: stored.apiUrl,
            tenantDomain: stored.tenantDomain, extensionNumber: stored.extensionNumber,
            sipPassword: password, sipDomain: stored.sipDomain, sipRegistrar: stored.sipRegistrar,
            sipTransport: stored.sipTransport, sipPort: stored.sipPort,
            displayName: stored.displayName, voicemailNumber: stored.voicemailNumber)
    }

    var jwt: String? {
        get { KeychainStore.get(KeychainStore.jwtKey) }
        set { KeychainStore.set(newValue ?? "", forKey: KeychainStore.jwtKey) }
    }

    var extensionId: String? {
        get { defaults.string(forKey: Key.extensionId) }
        set { defaults.set(newValue, forKey: Key.extensionId) }
    }

    var tenantId: String? {
        get { defaults.string(forKey: Key.tenantId) }
        set { defaults.set(newValue, forKey: Key.tenantId) }
    }

    var pbxDeviceId: String? {
        get { defaults.string(forKey: Key.pbxDeviceId) }
        set { defaults.set(newValue, forKey: Key.pbxDeviceId) }
    }

    /// The generation of the pair message the held account came from.
    var heldGeneration: Int64? {
        get { (defaults.object(forKey: Key.heldGeneration) as? NSNumber)?.int64Value }
        set { defaults.set(newValue.map { NSNumber(value: $0) }, forKey: Key.heldGeneration) }
    }

    /// The newest unpair seen: a pair message at or below it is late or replayed.
    var lastUnpairedGeneration: Int64 {
        get { (defaults.object(forKey: Key.lastUnpairedGeneration) as? NSNumber)?.int64Value ?? 0 }
        set { defaults.set(NSNumber(value: newValue), forKey: Key.lastUnpairedGeneration) }
    }

    /// The PBX refused the stored credentials: set up again from the iPhone.
    var needsPairing: Bool {
        get { defaults.bool(forKey: Key.needsPairing) }
        set { defaults.set(newValue, forKey: Key.needsPairing) }
    }

    /// The PBX answered 400 to registering a `watchos` device (it does not
    /// accept the platform yet). Recorded; not a pairing failure.
    var deviceRegistrationRefused: Bool {
        get { defaults.bool(forKey: Key.deviceRegistrationRefused) }
        set { defaults.set(newValue, forKey: Key.deviceRegistrationRefused) }
    }

    /// The phone's own outcomes for the PBX's call records, as it last sent
    /// them (`WatchRecentOutcomes`).
    var recentOutcomes: WatchRecentOutcomes? {
        get { WatchRecentOutcomes.decode(defaults.data(forKey: Key.recentOutcomes)) }
        set { defaults.set(newValue?.encoded(), forKey: Key.recentOutcomes) }
    }

    /// The phone's outcomes when they are about the held account's calls;
    /// none otherwise, and none before the phone has sent any.
    var heldAccountOutcomes: [String: RecentOutcome] {
        guard let held = heldIdentity, let recentOutcomes else { return [:] }
        return recentOutcomes.outcomes(tenantDomain: held.tenantDomain, extensionNumber: held.extensionNumber)
    }

    /// Forget the account, the session, the last "Talk on" choice, the
    /// phone's call outcomes, the complication's counts and any voicemail audio left behind; keeps
    /// `lastUnpairedGeneration`.
    func wipe() {
        KeychainStore.remove(KeychainStore.sipPasswordKey)
        KeychainStore.remove(KeychainStore.jwtKey)
        for key in [Key.account, Key.extensionId, Key.tenantId, Key.pbxDeviceId, Key.heldGeneration,
                    Key.needsPairing, Key.deviceRegistrationRefused, Key.recentOutcomes,
                    UserDefaultsLastChoiceStore.key] {
            defaults.removeObject(forKey: key)
        }
        pendingRemovals.prune { _ in false }
        glance.clear()
        // The company directory belongs to the account.
        FileDirectoryPersistence(folder: WatchDirectory.folder).removeAll()
        let files = FileManager.default
        for url in (try? files.contentsOfDirectory(at: temporaryDirectory, includingPropertiesForKeys: nil)) ?? []
        where url.lastPathComponent.hasPrefix("voicemail-") {
            try? files.removeItem(at: url)
        }
    }
}
