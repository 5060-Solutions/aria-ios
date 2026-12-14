import AriaKit
import Combine
import Foundation
import UIKit

/// What the phone remembers about the watch it set up.
protocol WatchPairingStore: AnyObject {
    /// The generation of the last pair or unpair the phone published.
    var generation: Int64 { get set }
    /// The watch's PBX device, once the watch reported one.
    var deviceId: String? { get set }
    /// Aria is set up on the watch (or the setup was sent).
    var paired: Bool { get set }
    /// The account was sent and the watch has not answered yet.
    var pending: Bool { get set }
    /// The watch (`WatchLink.watchId`) the person answered "Not Now" for:
    /// the home-screen card stays away until another watch is paired.
    var notNowWatchId: String? { get set }
    /// "Set Up Watches Automatically": on unless the person turned it off.
    var autoSetUp: Bool { get set }
    /// Not Now on the "Get Aria on your Apple Watch" card. For every watch:
    /// a watch without Aria has no id to remember it by.
    var installNotNow: Bool { get set }
    /// The watch whose last setup failed (signInFailed, rejected): not set
    /// up on its own again, also after a relaunch, until Set Up is tapped or
    /// another account signs in.
    var failedWatchId: String? { get set }
    /// The setup in progress started from the card or on its own: the card
    /// shows it and confirms it, also when it finishes after a relaunch.
    var announcesSetup: Bool { get set }
}

/// `WatchPairingStore` in UserDefaults. Not cleared by `AccountSettings.clear`:
/// sign-out goes through `WatchPairingController.signOut`, which needs it.
final class DefaultsWatchPairingStore: WatchPairingStore {
    enum Key {
        static let generation = "watch.generation"
        static let deviceId = "watch.deviceId"
        static let paired = "watch.paired"
        static let pending = "watch.pending"
        static let notNowWatchId = "watch.notNowWatchId"
        static let autoSetUp = "watch.autoSetUp"
        static let installNotNow = "watch.installNotNow"
        static let failedWatchId = "watch.failedWatchId"
        static let announcesSetup = "watch.announcesSetup"
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var generation: Int64 {
        get { (defaults.object(forKey: Key.generation) as? NSNumber)?.int64Value ?? 0 }
        set { defaults.set(NSNumber(value: newValue), forKey: Key.generation) }
    }

    var deviceId: String? {
        get { defaults.string(forKey: Key.deviceId) }
        set { defaults.set(newValue, forKey: Key.deviceId) }
    }

    var paired: Bool {
        get { defaults.bool(forKey: Key.paired) }
        set { defaults.set(newValue, forKey: Key.paired) }
    }

    var pending: Bool {
        get { defaults.bool(forKey: Key.pending) }
        set { defaults.set(newValue, forKey: Key.pending) }
    }

    var notNowWatchId: String? {
        get { defaults.string(forKey: Key.notNowWatchId) }
        set { defaults.set(newValue, forKey: Key.notNowWatchId) }
    }

    /// On when never set, existing installs included.
    var autoSetUp: Bool {
        get { defaults.object(forKey: Key.autoSetUp) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Key.autoSetUp) }
    }

    var installNotNow: Bool {
        get { defaults.bool(forKey: Key.installNotNow) }
        set { defaults.set(newValue, forKey: Key.installNotNow) }
    }

    var failedWatchId: String? {
        get { defaults.string(forKey: Key.failedWatchId) }
        set { defaults.set(newValue, forKey: Key.failedWatchId) }
    }

    var announcesSetup: Bool {
        get { defaults.bool(forKey: Key.announcesSetup) }
        set { defaults.set(newValue, forKey: Key.announcesSetup) }
    }
}

/// Remembers a watch for Not Now, Remove and failed setups.
enum WatchMemory {
    /// Stands for the watch that was away when it was declined (no id from
    /// WatchConnectivity then): replaced by its id when it is next seen.
    static let awayWatch = "*away"

    /// The value stored for the watch `watchId`.
    static func id(for watchId: String?) -> String { watchId ?? awayWatch }

    /// `stored` names the watch `watchId`.
    static func matches(_ stored: String?, _ watchId: String?) -> Bool {
        guard let stored else { return false }
        return stored == awayWatch || stored == (watchId ?? awayWatch)
    }
}

enum WatchPairingStatus: Equatable {
    /// No paired Apple Watch with the Aria watch app.
    case noWatch
    case off
    /// The account was sent; the watch finishes when the Aria app next runs.
    case waitingForWatch
    case paired
    /// The watch couldn't reach the PBX; it tries again when Aria next runs on it.
    case retrying
    case failed(WatchPairError)
}

/// The Settings "Apple Watch" section: always says where the watch stands.
enum WatchSectionState: Equatable {
    /// No WatchConnectivity (iPad): the section is not shown.
    case unsupported
    /// "No Apple Watch paired".
    case noWatch
    /// "Apple Watch paired, Aria not installed", with how to install it.
    case notInstalled
    /// "Apple Watch ready", with Set Up.
    case ready
    /// "Setting up…".
    case settingUp
    /// "Set up on Apple Watch", with Remove.
    case setUp

    static func resolve(status: WatchPairingStatus, session: WatchSessionState) -> WatchSectionState {
        switch status {
        case .paired: return .setUp
        case .waitingForWatch, .retrying: return .settingUp
        case .off, .failed: return .ready
        case .noWatch:
            guard session.isSupported else { return .unsupported }
            return session.isActivated && session.isPaired ? .notInstalled : .noWatch
        }
    }
}

/// The home-screen card for the Apple Watch.
enum WatchSetupCard: Equatable {
    /// "Use Aria on your Apple Watch?" with Set Up and Not Now.
    case offer
    /// Set Up was tapped, or setup started on its own: the watch finishes
    /// when Aria next runs on it.
    case waiting
    /// "Aria is set up on your Apple Watch.", after the setup the card or
    /// automatic setup started.
    case done
    /// "Get Aria on your Apple Watch": a paired watch without the Aria app.
    case install

    /// The card to show, if any. Offered while a watch with the Aria watch
    /// app is present and not set up, unless the person said Not Now for
    /// this watch; the watch asking (`requested`) offers it again. Never
    /// shown without an account to send (`hasAccount`), where Set Up could
    /// not do anything.
    static func resolve(status: WatchPairingStatus, watchId: String?, notNowWatchId: String?,
                        requested: Bool, startedFromCard: Bool, hasAccount: Bool,
                        canInstall: Bool = false, installNotNow: Bool = false,
                        confirming: Bool = false) -> WatchSetupCard? {
        switch status {
        case .off, .failed:
            guard hasAccount else { return nil }
            let declined = WatchMemory.matches(notNowWatchId, watchId)
            return requested || !declined ? .offer : nil
        case .waitingForWatch:
            return startedFromCard ? .waiting : nil
        case .paired:
            return confirming ? .done : nil
        case .noWatch:
            return canInstall && hasAccount && !installNotNow ? .install : nil
        case .retrying:
            return nil
        }
    }
}

/// Sets the Apple Watch up from the phone: sends the account with
/// `transferUserInfo`, publishes the pairing state as the application
/// context, reads the watch's answer, and removes the watch's PBX device on
/// unpair or sign-out.
///
/// Never logs a message dictionary or payload: they hold the SIP password.
@MainActor
final class WatchPairingController: ObservableObject, WatchSessionStateProviding {
    static let shared = WatchPairingController(
        link: WCWatchLink(),
        store: DefaultsWatchPairingStore(),
        account: { WatchPairingController.storedAccount(generation: $0) },
        removals: .live,
        now: { Int64(Date().timeIntervalSince1970 * 1000) },
        isForeground: { UIApplication.shared.applicationState == .active }
    )

    @Published private(set) var status: WatchPairingStatus = .noWatch
    /// The home-screen card, nil for none.
    @Published private(set) var setupCard: WatchSetupCard?
    /// The Settings "Apple Watch" section.
    @Published private(set) var section: WatchSectionState = .unsupported
    /// "Set Up Watches Automatically".
    @Published private(set) var autoSetUp: Bool

    private let link: WatchLink
    let store: WatchPairingStore
    private let account: (Int64) -> WatchAccountPayload?
    /// Removes the watch's PBX device and retries until the PBX says it is gone.
    let removals: WatchRemovalQueue
    private let now: () -> Int64
    /// Aria is in the foreground: automatic setup runs only then, or when the watch asks.
    private let isForeground: () -> Bool
    var sessionState: WatchSessionState { link.sessionState }
    /// Called after every state refresh: a WatchConnectivity change, a pair or
    /// an unpair. The watch-connected report follows it.
    var onChange: (() -> Void)?
    /// Awaited when an unpair starts, before the watch's PBX device goes.
    var beforeUnpair: (() async -> Void)?
    /// An unpair has started and not finished: nothing may report the watch
    /// as connected until the store says unpaired.
    var isUnpairing: Bool { unpairing }
    /// The watch's last failure, shown until the next pair or unpair.
    private var lastError: WatchPairError?
    /// An unpair is in progress: the watch's answers are stale.
    private var unpairing = false
    /// The unpaired watch asked for setup since the last answer on the phone.
    private var setupRequested = false
    /// The pairing in progress started from the home-screen card or on its own.
    private var startedFromCard: Bool {
        get { store.announcesSetup }
        set { if store.announcesSetup != newValue { store.announcesSetup = newValue } }
    }
    /// The watch finished a setup the card or automatic setup started: the
    /// card confirms it until dismissed.
    private var confirming = false
    /// WatchConnectivity was started: nothing is set up on its own before.
    private var activated = false
    /// Signed out: the account is about to be cleared and must not be sent
    /// again. Lifted by the next sign-in (`accountAdded`).
    private var autoSetUpBlocked = false
    /// History's newest outcomes for the watch's Recents, and the last ones
    /// sent to the watch set up now (nil: none sent to it yet).
    private var recentOutcomes: WatchRecentOutcomes?
    private var sentRecentOutcomes: WatchRecentOutcomes?
    private var historyFeed: AnyCancellable?

    init(link: WatchLink, store: WatchPairingStore, account: @escaping (Int64) -> WatchAccountPayload?,
         removals: WatchRemovalQueue, now: @escaping () -> Int64,
         isForeground: @escaping () -> Bool = { true }) {
        self.link = link
        self.store = store
        self.account = account
        self.removals = removals
        self.now = now
        self.isForeground = isForeground
        self.autoSetUp = store.autoSetUp
        // A pending pair can't be paired; the store wins over the link at launch.
        refresh()
    }

    /// Start WatchConnectivity. Not called in fixture mode.
    func activate() {
        link.onMessage = { [weak self] message in self?.handle(message) }
        link.onStateChange = { [weak self] in self?.refresh() }
        link.onWatchChanged = { [weak self] in
            Task { await self?.watchChanged() }
        }
        link.activate()
        activated = true
        refresh()
    }

    func refresh() {
        updateStatus()
        rememberAwayWatch()
        if autoSetUpIsDue {
            // pair() refreshes again, now waiting for the watch.
            startedFromCard = true
            pair()
            if store.paired { return }
        }
        switch status {
        case .waitingForWatch, .retrying: break
        case .noWatch, .off, .paired, .failed: startedFromCard = false
        }
        if status != .paired { confirming = false }
        let session = link.sessionState
        let canInstall = status == .noWatch && session.isActivated && session.isPaired
            && !session.isWatchAppInstalled
        let card = WatchSetupCard.resolve(
            status: status, watchId: link.watchId, notNowWatchId: store.notNowWatchId,
            requested: setupRequested, startedFromCard: startedFromCard,
            hasAccount: offersSetup || canInstall ? account(store.generation) != nil : false,
            canInstall: canInstall, installNotNow: store.installNotNow, confirming: confirming)
        if card != setupCard { setupCard = card }
        let section = WatchSectionState.resolve(status: status, session: session)
        if section != self.section { self.section = section }
        if autoSetUp != store.autoSetUp { autoSetUp = store.autoSetUp }
        sendRecentOutcomesIfDue()
        onChange?()
    }

    /// The card could offer setup: only then is the stored account read.
    private var offersSetup: Bool {
        switch status {
        case .off, .failed: return true
        case .noWatch, .waitingForWatch, .paired, .retrying: return false
        }
    }

    /// Set the watch up without a tap: the switch is on, a watch with the
    /// Aria app is not set up and was not declined (Not Now or Remove), Aria
    /// is in the foreground or the watch asked, and there is an account to
    /// send. Never after a failure (`.failed`): that waits for a tap.
    private var autoSetUpIsDue: Bool {
        guard store.autoSetUp, activated, !autoSetUpBlocked, !unpairing, status == .off,
              link.hasWatchApp, !WatchMemory.matches(store.notNowWatchId, link.watchId),
              !WatchMemory.matches(store.failedWatchId, link.watchId),
              setupRequested || isForeground()
        else { return false }
        return account(store.generation) != nil
    }

    /// A watch declined or failed while away is the one seen next: name it.
    private func rememberAwayWatch() {
        guard let watchId = link.watchId else { return }
        if store.notNowWatchId == WatchMemory.awayWatch { store.notNowWatchId = watchId }
        if store.failedWatchId == WatchMemory.awayWatch { store.failedWatchId = watchId }
    }

    /// Aria came to the foreground: a watch waiting for setup is set up now.
    func becameActive() {
        refresh()
    }

    /// A new account was saved (sign-in): a watch can be set up with it.
    func accountAdded() {
        autoSetUpBlocked = false
        // The new account may sign in where the old one failed.
        store.failedWatchId = nil
        if !store.paired { lastError = nil }
        refresh()
    }

    /// "Set Up Watches Automatically". Turning it on also lifts Not Now for
    /// this watch: the person asked for it.
    func setAutoSetUp(_ on: Bool) {
        store.autoSetUp = on
        if on {
            store.notNowWatchId = nil
            store.failedWatchId = nil
        }
        refresh()
    }

    /// The confirmation card was dismissed.
    func dismissConfirmation() {
        confirming = false
        refresh()
    }

    /// Not Now on the "Get Aria on your Apple Watch" card.
    func notNowInstall() {
        store.installNotNow = true
        refresh()
    }

    /// Set Up on the home-screen card: the same pairing as the Settings switch.
    func setUpFromCard() {
        startedFromCard = true
        pair()
        if !store.paired { startedFromCard = false }
        refresh()
    }

    /// Not Now on the card: remembered for this watch only.
    func notNow() {
        rememberNotNow()
        refresh()
    }

    /// Remove in Settings: the watch is unpaired, and neither the card nor
    /// automatic setup offers it again for this watch.
    func remove() async {
        rememberNotNow()
        await unpair()
    }

    private func rememberNotNow() {
        store.notNowWatchId = WatchMemory.id(for: link.watchId)
        setupRequested = false
        startedFromCard = false
    }

    private func updateStatus() {
        if unpairing {
            // The store says paired until the unregister finishes; the switch stays off.
            status = link.hasWatchApp ? .off : .noWatch
        } else if store.paired {
            if store.pending {
                status = lastError == .network ? .retrying : .waitingForWatch
            } else {
                status = .paired
            }
        } else if !link.hasWatchApp {
            status = .noWatch
        } else if let lastError, lastError != .network {
            // A network failure never ends the pairing (it stays `.retrying`).
            status = .failed(lastError)
        } else {
            status = .off
        }
    }

    func pair() {
        guard link.hasWatchApp, !store.paired else { return }
        let generation = WatchPairingRules.nextGeneration(previous: store.generation, nowMillis: now())
        guard let payload = account(generation) else {
            AppLog.shared.log("Watch", "Not set up: no account to send")
            return
        }
        let message: [String: Any]
        do {
            message = try payload.message()
        } catch {
            AppLog.shared.log("Watch", "Could not encode the pair message")
            return
        }
        store.generation = generation
        store.deviceId = nil
        store.paired = true
        store.pending = true
        // A new setup may be another account: the watch gets the outcomes
        // again, after the pair (`refresh` below).
        sentRecentOutcomes = nil
        // Set up (by a tap or on its own): no longer declined or failed.
        store.notNowWatchId = nil
        store.failedWatchId = nil
        lastError = nil
        setupRequested = false
        link.transfer(message)
        publish(WatchPairingState(generation: generation, paired: true))
        AppLog.shared.log("Watch", "Sent \(WatchMessageKind.pair.rawValue)")
        refresh()
    }

    func unpair() async {
        unpairing = true
        refresh()
        await beforeUnpair?()
        // The server removal must not wait for the watch, and the switch does
        // not wait for the server: the removal is queued and retried.
        if let deviceId = store.deviceId, let account = removals.currentAccount {
            removals.enqueue(deviceId: deviceId, account: account)
        }
        unpairing = false
        publishUnpaired()
    }

    /// Sign-out: queue the removal with the captured JWT (kept in memory for
    /// the in-session retries only), then publish the unpaired state. Never
    /// waits for the PBX. Runs before the account is cleared, without
    /// `PbxSession`, which would log in again with the account being removed;
    /// `account` is who is signing out.
    ///
    /// No final watch-connected "false" is sent, unlike `unpair()`: the
    /// watch's PBX device is removed at the same time, and the PBX forgets
    /// the report with it. A report would also need the account that is going.
    func signOut(jwt: String, account: AccountIdentity) {
        // The account is cleared next: never send it again on its own.
        autoSetUpBlocked = true
        guard store.paired || store.deviceId != nil else { return }
        if let deviceId = store.deviceId, !account.apiUrl.isEmpty {
            removals.enqueue(deviceId: deviceId, account: account, capturedJwt: jwt)
        }
        publishUnpaired()
    }

    /// A new code replaced the signed-in account. Another account (server,
    /// domain or extension): the watch is signed out with the old account's
    /// JWT and API URL, captured before the new account was saved. The same
    /// account with a new password: the watch is sent the new one.
    func accountReplaced(previous: AccountSettings, previousPassword: String?, jwt: String,
                         current: AccountSettings, password: String) {
        let sameAccount = previous.apiUrl == current.apiUrl && previous.domain == current.domain
            && previous.username == current.username
        guard sameAccount else {
            signOut(jwt: jwt, account: previous.watchIdentity)
            return
        }
        guard previousPassword != password, store.paired, !unpairing else { return }
        // A queued pair holds the old password.
        link.cancelPendingTransfers()
        let deviceId = store.deviceId
        store.paired = false
        pair()
        if !store.paired {
            // Not sent (no watch app right now): sign the watch out instead.
            store.paired = true
            store.deviceId = deviceId
            signOut(jwt: jwt, account: previous.watchIdentity)
        }
    }

    /// The stored account changed in place (the SIP server was repaired,
    /// `SipServerRepair`): send it to a paired watch again. Never signs the
    /// watch out; without the watch app reachable, nothing is sent.
    func accountUpdated() {
        guard store.paired, !unpairing, link.hasWatchApp else { return }
        // A queued pair holds the old account.
        link.cancelPendingTransfers()
        let deviceId = store.deviceId
        store.paired = false
        pair()
        if !store.paired {
            // Not sent (no account to send right now): keep the pairing.
            store.paired = true
            store.deviceId = deviceId
            refresh()
        }
    }

    /// The user switched to another Apple Watch: the new one holds no account.
    /// Remove the old watch's device and turn the switch off.
    func watchChanged() async {
        setupRequested = false
        startedFromCard = false
        guard store.paired || store.deviceId != nil, !unpairing else { return }
        await unpair()
    }

    /// pair-result, signed-out and setup-request from the watch.
    func handle(_ message: [String: Any]) {
        if WatchSetupRequest.isRequest(message) {
            AppLog.shared.log("Watch", "Received \(WatchMessageKind.setupRequest.rawValue)")
            // Shows the card, or sets the watch up when automatic setup is on.
            guard !store.paired, !unpairing else { return }
            setupRequested = true
            refresh()
        } else if let result = WatchPairResult.from(message: message) {
            AppLog.shared.log("Watch", "Received \(WatchMessageKind.pairResult.rawValue)")
            handle(result)
        } else if let state = WatchPairingState.fromSignedOut(message: message) {
            AppLog.shared.log("Watch", "Received \(WatchMessageKind.signedOut.rawValue)")
            handleSignedOut(state)
        }
    }

    private func handle(_ result: WatchPairResult) {
        guard !unpairing, store.paired, result.generation == store.generation else { return }
        if result.error == .network {
            // The watch keeps the account and tries again when Aria next runs
            // on it: the pairing stays pending, with the reason in the footer.
            lastError = .network
            store.pending = true
        } else if let error = result.error, error != .platformUnsupported {
            // The switch goes off; so does the published state. A watch that
            // was set up and is now refused can't remove its own device.
            if let deviceId = store.deviceId, let account = removals.currentAccount {
                removals.enqueue(deviceId: deviceId, account: account)
            }
            lastError = error
            // Not set up on its own again: that would fail the same way.
            store.failedWatchId = WatchMemory.id(for: link.watchId)
            store.deviceId = nil
            store.paired = false
            store.pending = false
            publish(WatchPairingState(generation: store.generation, paired: false))
        } else {
            // platform_unsupported: the watch is set up, only its PBX device is missing.
            store.deviceId = result.deviceId
            store.pending = false
            lastError = nil
            if startedFromCard { confirming = true }
        }
        refresh()
    }

    /// The watch signed itself out of this pairing.
    private func handleSignedOut(_ state: WatchPairingState) {
        guard !unpairing, store.paired, state.generation == store.generation else { return }
        // The watch may not have finished removing its own device: remove it
        // here too (204 or 404 when it is already gone).
        if let deviceId = store.deviceId, let account = removals.currentAccount {
            removals.enqueue(deviceId: deviceId, account: account)
        }
        store.deviceId = nil
        store.paired = false
        store.pending = false
        lastError = nil
        // Signed out on the watch on purpose: the card does not offer it again.
        rememberNotNow()
        publish(WatchPairingState(generation: store.generation, paired: false))
        refresh()
    }

    /// Cancel a still-queued pair message, publish a new generation with
    /// `paired: false`, then clear the store; each step runs even if
    /// publishing fails (the watch is out of reach).
    private func publishUnpaired() {
        link.cancelPendingTransfers()
        let generation = WatchPairingRules.nextGeneration(previous: store.generation, nowMillis: now())
        store.generation = generation
        publish(WatchPairingState(generation: generation, paired: false))
        store.deviceId = nil
        store.paired = false
        store.pending = false
        sentRecentOutcomes = nil
        lastError = nil
        refresh()
    }

    private func publish(_ state: WatchPairingState) {
        do {
            try link.updateState(try state.context())
        } catch {
            AppLog.shared.log("Watch", "Could not publish the pairing state")
        }
    }

    // MARK: - Recents outcomes

    /// Keep the watch's Recents in step with History: what History says about
    /// the calls it matched to the PBX's records (`WatchRecentOutcomes`).
    func followHistory(_ history: CallHistoryStore,
                       account: @escaping () -> AccountSettings = { AccountSettings.load() }) {
        historyFeed = history.$records
            .map { records in
                let settings = account()
                return WatchRecentOutcomes(records: records, tenantDomain: settings.domain,
                                           extensionNumber: settings.username)
            }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] outcomes in
                MainActor.assumeIsolated { self?.shareRecentOutcomes(outcomes) }
            }
    }

    /// History's newest outcomes: sent to a set-up watch now, or once one is
    /// set up. Only a change is sent.
    func shareRecentOutcomes(_ outcomes: WatchRecentOutcomes) {
        recentOutcomes = outcomes
        sendRecentOutcomesIfDue()
    }

    private func sendRecentOutcomesIfDue() {
        guard let recentOutcomes, recentOutcomes != sentRecentOutcomes,
              store.paired, !unpairing, link.hasWatchApp else { return }
        do {
            // Holds record ids and outcomes only, never a number or a name.
            link.transferReplacingQueued(try recentOutcomes.message())
            sentRecentOutcomes = recentOutcomes
        } catch {
            AppLog.shared.log("Watch", "Could not encode the recent call outcomes")
        }
    }

    // MARK: - Account

    /// The stored account, or nil when not signed in.
    static func storedAccount(generation: Int64) -> WatchAccountPayload? {
        let settings = AccountSettings.load()
        guard settings.isProvisioned, !settings.apiUrl.isEmpty,
              let password = KeychainStore.get(KeychainStore.sipPasswordKey), !password.isEmpty
        else { return nil }
        return payload(for: settings, password: password, generation: generation)
    }

    static func payload(for account: AccountSettings, password: String, generation: Int64) -> WatchAccountPayload {
        WatchAccountPayload(
            generation: generation,
            apiUrl: account.apiUrl,
            tenantDomain: account.domain,
            extensionNumber: account.username,
            sipPassword: password,
            sipDomain: account.domain,
            sipRegistrar: account.registrar.isEmpty ? nil : account.registrar,
            sipTransport: account.effectiveTransport,
            sipPort: account.effectivePort,
            displayName: account.displayName,
            voicemailNumber: account.voicemailNumber.isEmpty ? nil : account.voicemailNumber
        )
    }
}
