import Foundation
import SwiftUI
import UIKit

/// A dotted numeric version ("1.1.2", "26.0", "1.2.3.4"). Missing components
/// count as zero, so "1.1" == "1.1.0". Anything else (letters, empty
/// components) does not parse: no version, no prompt.
struct VersionNumber: Comparable, CustomStringConvertible {
    let components: [Int]

    init?(_ string: String) {
        let parts = string.trimmingCharacters(in: .whitespaces).split(separator: ".", omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.count <= 4 else { return nil }
        var values: [Int] = []
        for part in parts {
            guard !part.isEmpty, part.allSatisfy(\.isASCII), part.allSatisfy(\.isNumber), let value = Int(part) else { return nil }
            values.append(value)
        }
        components = values
    }

    var description: String { components.map(String.init).joined(separator: ".") }

    static func < (lhs: VersionNumber, rhs: VersionNumber) -> Bool {
        let count = max(lhs.components.count, rhs.components.count)
        for i in 0..<count {
            let l = i < lhs.components.count ? lhs.components[i] : 0
            let r = i < rhs.components.count ? rhs.components[i] : 0
            if l != r { return l < r }
        }
        return false
    }

    static func == (lhs: VersionNumber, rhs: VersionNumber) -> Bool { !(lhs < rhs) && !(rhs < lhs) }
}

/// The iOS half of https://aria-softphone.com/app-versions.json
/// (aria-website README "App versions").
struct UpdateConfig: Decodable, Equatable {
    var minimum: String
    var latest: String?
    /// Optional text for "Update Required", keyed by language; "en" is the fallback.
    var message: [String: String]?

    private struct File: Decodable { var ios: UpdateConfig }

    /// Nil for anything that is not a usable config: no prompt is better than a wrong one.
    static func parse(_ data: Data) -> UpdateConfig? {
        guard let config = try? JSONDecoder().decode(File.self, from: data).ios,
              VersionNumber(config.minimum) != nil else { return nil }
        return config
    }
}

/// The App Store's current release, from the lookup API.
struct StoreRelease: Equatable, Codable {
    var version: String
    var minimumOSVersion: String?

    /// `results[0]` of https://itunes.apple.com/lookup?id=…; nil without one.
    static func parse(_ data: Data) -> StoreRelease? {
        struct Response: Decodable {
            struct Result: Decodable {
                var version: String
                var minimumOsVersion: String?
            }
            var results: [Result]
        }
        guard let result = try? JSONDecoder().decode(Response.self, from: data).results.first,
              VersionNumber(result.version) != nil else { return nil }
        return StoreRelease(version: result.version, minimumOSVersion: result.minimumOsVersion)
    }
}

/// What the last checks found, persisted between launches.
struct UpdateState: Equatable, Codable {
    /// From app-versions.json; nil until one has been read.
    var minimum: String?
    var message: [String: String] = [:]
    /// The App Store's current version.
    var storeVersion: String?
    /// Whether this device's iOS can install `storeVersion`; nil when unknown.
    var storeInstallable: Bool?
    /// The store version whose banner was dismissed.
    var dismissedVersion: String?
}

/// The rules behind the update prompts; unit-tested.
enum UpdatePolicy {
    static let checkInterval: TimeInterval = 24 * 60 * 60

    /// At most one check a day. A last check in the future (the clock moved
    /// back) counts as long ago, so a wrong clock cannot stop checks for good.
    static func isDue(lastCheck: Date?, now: Date) -> Bool {
        guard let lastCheck else { return true }
        return lastCheck > now || now.timeIntervalSince(lastCheck) >= checkInterval
    }

    /// The installed version is older than the published minimum, and the
    /// App Store can give this device one that meets it. Unknown or
    /// unparseable versions: never. A store release this iOS cannot install,
    /// or one still below the minimum (a stale lookup), would leave nothing to
    /// update to, so it does not block either. With the store unknown (the
    /// lookup failed) the minimum alone decides: Update opens the App Store.
    static func isRequired(installed: String, state: UpdateState) -> Bool {
        guard let minimum = state.minimum.flatMap(VersionNumber.init), let mine = VersionNumber(installed),
              mine < minimum else { return false }
        guard let store = state.storeVersion.flatMap(VersionNumber.init) else { return true }
        return state.storeInstallable != false && store >= minimum
    }

    /// "Update Required" covers the app only with no call at all (ringing,
    /// connecting, connected or held): the call screen always wins, and
    /// CallKit answers from the system UI whatever the app shows.
    static func showRequiredScreen(installed: String, state: UpdateState, callActive: Bool) -> Bool {
        !callActive && isRequired(installed: installed, state: state)
    }

    /// The store has something newer that has not been dismissed, and the
    /// required screen is not up.
    static func showBanner(installed: String, state: UpdateState) -> Bool {
        guard let store = state.storeVersion, let storeVersion = VersionNumber(store),
              let mine = VersionNumber(installed) else { return false }
        return mine < storeVersion
            && state.storeInstallable != false
            && state.dismissedVersion != store
            && !isRequired(installed: installed, state: state)
    }

    /// Whether this device can install `release` (its minimum iOS).
    static func canInstall(_ release: StoreRelease, osVersion: String) -> Bool {
        guard let needed = release.minimumOSVersion.flatMap(VersionNumber.init) else { return true }
        guard let os = VersionNumber(osVersion) else { return false }
        return os >= needed
    }

    /// The config's message in `language` ("de", "de-AT"), else English, else nil (the app's own text).
    static func localizedMessage(_ message: [String: String], language: String) -> String? {
        let code = language.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? ""
        return message[code] ?? message["en"]
    }
}

/// Network reads behind the checks. Both answer nil on any failure.
protocol StoreUpdateFetching: Sendable {
    func fetchConfig() async -> UpdateConfig?
    func fetchStoreRelease() async -> StoreRelease?
}

struct LiveStoreUpdateFetcher: StoreUpdateFetching {
    static let configURL = URL(string: "https://aria-softphone.com/app-versions.json")!
    var session: URLSession = .shared
    /// The storefront to ask; the lookup answers nothing where the app is not sold.
    var country: String? = Locale.current.region?.identifier.lowercased()

    func fetchConfig() async -> UpdateConfig? {
        await get(URLRequest(url: Self.configURL, cachePolicy: .reloadRevalidatingCacheData, timeoutInterval: 15))
            .flatMap(UpdateConfig.parse)
    }

    func fetchStoreRelease() async -> StoreRelease? {
        var components = URLComponents(string: "https://itunes.apple.com/lookup")!
        components.queryItems = [URLQueryItem(name: "id", value: StoreUpdates.appStoreId)]
            + (country.map { [URLQueryItem(name: "country", value: $0)] } ?? [])
        guard let url = components.url else { return nil }
        return await get(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15))
            .flatMap(StoreRelease.parse)
    }

    private func get(_ request: URLRequest) async -> Data? {
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return data
    }
}

/// App Store updates and the minimum version from app-versions.json.
///
/// - The App Store has a newer version: a dismissible banner whose Update
///   opens the App Store page; Not Now hides it until a newer version.
/// - The installed version is below the published minimum: a full-screen
///   "Update Required" (never during a call; emergency calls stay one tap
///   away through the phone's own dialer).
///
/// Checked when the app becomes active, at most once a day. Off in fixture
/// mode, which sets its own state with `applyFixture`.
@MainActor
final class StoreUpdates: ObservableObject {
    static let shared = StoreUpdates()
    static let appStoreId = "6840804628"
    static let appStoreURL = URL(string: "itms-apps://apps.apple.com/app/id6840804628")!

    @Published private(set) var state: UpdateState

    private let fetcher: StoreUpdateFetching
    private let defaults: UserDefaults
    private let now: () -> Date
    let installedVersion: String
    private let osVersion: String
    private var checking = false
    /// Replaced in tests and fixture mode, which must never leave the app.
    var openURL: (URL) -> Void = { UIApplication.shared.open($0) }

    private static let stateKey = "storeUpdates.state"
    private static let lastCheckKey = "storeUpdates.lastCheck"

    init(
        fetcher: StoreUpdateFetching = LiveStoreUpdateFetcher(),
        defaults: UserDefaults = .standard,
        now: @escaping () -> Date = Date.init,
        installedVersion: String = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "",
        osVersion: String = UIDevice.current.systemVersion
    ) {
        self.fetcher = fetcher
        self.defaults = defaults
        self.now = now
        self.installedVersion = installedVersion
        self.osVersion = osVersion
        state = defaults.data(forKey: Self.stateKey).flatMap { try? JSONDecoder().decode(UpdateState.self, from: $0) } ?? UpdateState()
    }

    var showsBanner: Bool { UpdatePolicy.showBanner(installed: installedVersion, state: state) }

    func showsRequired(callActive: Bool) -> Bool {
        UpdatePolicy.showRequiredScreen(installed: installedVersion, state: state, callActive: callActive)
    }

    var requiredMessage: String? {
        UpdatePolicy.localizedMessage(state.message, language: AppLanguage.currentCode() ?? "en")
    }

    /// Launch and every return to the foreground: at most one check a day,
    /// except while "Update Required" is up, so a lowered minimum lets people
    /// back in at once.
    func becameActive() async {
        let due = UpdatePolicy.isRequired(installed: installedVersion, state: state)
            || UpdatePolicy.isDue(lastCheck: defaults.object(forKey: Self.lastCheckKey) as? Date, now: now())
        guard !checking, due else { return }
        checking = true
        defer { checking = false }
        async let config = fetcher.fetchConfig()
        async let release = fetcher.fetchStoreRelease()
        let (fetched, store) = await (config, release)
        var next = state
        // A failed read keeps the last minimum; with none there is no prompt.
        if let fetched {
            next.minimum = fetched.minimum
            next.message = fetched.message ?? [:]
        }
        // A failed lookup keeps what the last one found.
        if let store {
            next.storeVersion = store.version
            next.storeInstallable = UpdatePolicy.canInstall(store, osVersion: osVersion)
        }
        save(next)
        // Only a successful read counts as today's check; a failure tries again next time.
        if fetched != nil { defaults.set(now(), forKey: Self.lastCheckKey) }
    }

    /// Not Now: hidden until the store has a newer version than this one.
    func dismissBanner() {
        var next = state
        next.dismissedVersion = next.storeVersion
        save(next)
    }

    func openAppStore() {
        openURL(Self.appStoreURL)
    }

    /// Fixture mode: the prompts with canned versions, nothing saved.
    func applyFixture(_ fixture: UpdateState) {
        state = fixture
    }

    private func save(_ next: UpdateState) {
        state = next
        if let data = try? JSONEncoder().encode(next) { defaults.set(data, forKey: Self.stateKey) }
    }
}
