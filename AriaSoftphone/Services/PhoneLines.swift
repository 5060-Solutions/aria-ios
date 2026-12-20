import AriaKit
import Combine
import Foundation

enum LineSetupError: LocalizedError {
    case duplicate, failed, primaryRequired, pushRequired, unsupported, inUse

    var errorDescription: String? {
        switch self {
        case .duplicate: return String(localized: "This account is already on this phone.")
        case .failed: return String(localized: "Couldn’t add this account. Check the sign-in details and your connection. Your existing lines haven’t changed.")
        case .primaryRequired: return String(localized: "Connect your primary account before adding another one.")
        case .pushRequired: return String(localized: "This phone hasn’t finished setting up call notifications. Try again in a moment.")
        case .unsupported: return String(localized: "This server didn’t accept an additional line. Ask your administrator to check support for multiple accounts.")
        case .inUse: return String(localized: "Finish the call before removing this account.")
        }
    }
}

/// A small synchronous routing table for PushKit, CallKit and the UI. The primary
/// session remains the owner of voicemail, messages and the paired watch.
/// A line selection never resets an engine or changes the signed-in account.
final class PhoneLines: ObservableObject, @unchecked Sendable {
    static let shared = PhoneLines()
    private let lock = NSLock()
    private var primary: CallingAccount?
    private var extras: [AdditionalCallingLine] = []
    private var selected: String?
    private var generation = 0
    private var adding: Set<String> = []
    private var retiring: [String: Task<Void, Never>] = [:]
    private var bindings = CallLineBindings()
    private var restored = false
    private var view = CallingAccounts()
    private init() {}

    var snapshot: CallingAccounts { lock.withLock { view } }
    var engines: [AriaMobileEngine] { sessions.compactMap(\.engine) }
    private var sessions: [AdditionalCallingLine] { lock.withLock { extras } }
    func line(_ id: String) -> AdditionalCallingLine? { sessions.first { $0.saved.id == id } }
    func route(_ key: String) -> String? { lock.withLock { bindings.route(key) } }

    func credentials(_ id: String?) -> SipCredentials? {
        if let id {
            guard let line = line(id)?.saved else { return nil }
            return line.account.sipCredentials(password: line.password)
        }
        let account = AccountSettings.load()
        guard account.isProvisioned, let password = KeychainStore.get(KeychainStore.sipPasswordKey),
              !password.isEmpty else { return nil }
        return account.sipCredentials(password: password)
    }

    func gateway(for recipient: CallingAccount) -> String {
        if recipient.primary { return AccountSettings.load().gatewayUrl }
        return line(recipient.id)?.saved.account.gatewayUrl ?? ""
    }

    func bind(_ key: String, to id: String?) -> Bool {
        lock.withLock {
            if let id, !view.lines.contains(where: { $0.route == id }) { return false }
            return bindings.bind(key, to: id)
        }
    }

    func bindIncoming(token: String, recipient: CallingAccount) -> Bool {
        lock.withLock {
            guard view.lines.contains(where: { $0.id == recipient.id && $0.route == recipient.route }) else { return false }
            return bindings.bindIncoming(token: token, to: recipient.route)
        }
    }

    func finish(_ keys: [String?]) {
        lock.withLock { bindings.finish(keys: keys.compactMap { $0 }) }
    }

    /// Called before PushKit is installed and after a primary login. Keychain
    /// unavailability before first unlock is temporary and must never clear lines.
    func restore() {
        let account = AccountSettings.load()
        guard account.isProvisioned else { return }
        let owner = CallingAccount.canonicalID(UserDefaults.standard.string(forKey: AccountSettings.Key.extensionId)) ?? ""
        lock.withLock {
            if primary?.id != owner {
                generation += 1
                extras.forEach(retireLocked)
                extras = []
                selected = nil
                restored = false
            }
            primary = CallingAccount(
                id: owner, name: account.displayName, number: account.username,
                domain: account.domain, primary: true
            )
            if !restored, !owner.isEmpty {
                let result = KeychainStore.read(KeychainStore.callingAccountsKey)
                if case .unavailable = result {
                    publishLocked()
                    return
                }
                if let saved = SavedCallingAccounts.load(owner: owner, value: result.value) {
                    extras = saved.lines.map { AdditionalCallingLine(record: $0) }
                    selected = saved.selected
                }
                restored = true
            }
            publishLocked()
        }
        refresh()
    }

    func refresh(networkChanged: Bool = false) {
        sessions.forEach { $0.refresh(networkChanged: networkChanged) }
    }

    func changed(_ line: AdditionalCallingLine, persist: Bool = false) {
        lock.withLock {
            guard extras.contains(where: { $0 === line }) else { return }
            if persist { _ = saveLocked() }
            publishLocked()
        }
    }

    private func saveLocked() -> Bool {
        guard let owner = primary?.id, !owner.isEmpty, restored else { return false }
        if extras.isEmpty { return KeychainStore.remove(KeychainStore.callingAccountsKey) }
        let state = SavedCallingAccounts(owner: owner, lines: extras.map(\.saved), selected: selected)
        guard let value = try? state.encoded() else { return false }
        return KeychainStore.set(value, forKey: KeychainStore.callingAccountsKey)
    }

    private func publishLocked() {
        let accounts = CallingAccounts(lines: [primary].compactMap { $0 } + extras.map(\.display), outboundID: selected)
        guard view != accounts else { return }
        view = accounts
        notify()
    }

    private func notify() {
        DispatchQueue.main.async { self.objectWillChange.send() }
    }

    func select(_ route: String?) {
        lock.withLock {
            #if DEBUG
            if FixtureMode.isActive { view.select(route); notify(); return }
            #endif
            guard view.multiple, view.outboundID != route,
                  view.lines.contains(where: { $0.route == route }) else { return }
            selected = route
            if !saveLocked() { selected = view.outboundID }
            publishLocked()
        }
    }

    /// Only install a line after the PBX and gateway have both accepted it.
    /// Concurrent QR confirmations cannot register the same device twice.
    func add(_ credentials: ProvisioningCredentials) async throws {
        let account = AccountSettings(provisioning: credentials)
        guard !FixtureMode.isActive, account.isProvisioned, !credentials.password.isEmpty,
              isValidProvisioningDestination(apiUrl: account.apiUrl, server: account.registrar),
              isValidTransport(account.transport) else { throw LineSetupError.failed }
        let epoch = try lock.withLock {
            guard restored, primary?.id.isEmpty == false else { throw LineSetupError.primaryRequired }
            return generation
        }
        guard let push = SipEngineManager.shared.currentPushToken else { throw LineSetupError.pushRequired }
        do {
            let login = try await PbxApiClient(baseUrl: account.apiUrl).extensionLogin(
                extensionNumber: account.username, password: credentials.password, tenantDomain: account.domain
            )
            guard let id = CallingAccount.canonicalID(login.extensionId), !login.tenantId.isEmpty else {
                throw LineSetupError.failed
            }
            let previous = try lock.withLock {
                guard generation == epoch else { throw LineSetupError.primaryRequired }
                guard !view.lines.contains(where: { $0.id == id }), adding.insert(id).inserted else {
                    throw LineSetupError.duplicate
                }
                return retiring[id]
            }
            let line = AdditionalCallingLine(
                record: SavedCallingLine(id: id, account: account, password: credentials.password,
                                         tenantID: login.tenantId), jwt: login.jwt
            )
            defer {
                lock.withLock {
                    adding.remove(id)
                    if !extras.contains(where: { $0 === line }), !line.saved.deviceID.isEmpty { retireLocked(line) }
                }
            }
            await previous?.value
            guard lock.withLock({ generation == epoch }) else { throw LineSetupError.primaryRequired }
            try await line.provision(push: push)
            try lock.withLock {
                guard generation == epoch else { throw LineSetupError.primaryRequired }
                extras.append(line)
                guard saveLocked() else {
                    extras.removeLast()
                    throw LineSetupError.failed
                }
                publishLocked()
            }
        } catch let error as LineSetupError {
            throw error
        } catch PbxApiClient.ApiError.httpError(let code, _) where code == 400 || code == 422 {
            throw LineSetupError.unsupported
        } catch {
            throw LineSetupError.failed
        }
    }

    @MainActor
    func remove(_ id: String) throws {
        guard !CallManager.shared.registry.calls.contains(where: { $0.lineID == id }) else {
            throw LineSetupError.inUse
        }
        try lock.withLock {
            #if DEBUG
            if FixtureMode.isActive { view.remove(id); notify(); return }
            #endif
            guard let index = extras.firstIndex(where: { $0.saved.id == id }) else { return }
            let line = extras.remove(at: index)
            if selected == id { selected = nil }
            guard saveLocked() else {
                extras.insert(line, at: index)
                selected = view.outboundID
                throw SipError.keychainLocked
            }
            publishLocked()
            retireLocked(line)
        }
    }

    private func retireLocked(_ line: AdditionalCallingLine) {
        let id = line.saved.id
        let work = line.retire()
        retiring[id] = work
        Task {
            await work.value
            self.lock.withLock {
                if self.retiring[id] == work { self.retiring[id] = nil }
            }
        }
    }

    func signOut() {
        lock.withLock {
            generation += 1
            extras.forEach(retireLocked)
            selected = nil
            primary = nil
            extras = []
            restored = false
            KeychainStore.remove(KeychainStore.callingAccountsKey)
            publishLocked()
        }
    }

    #if DEBUG
    func applyFixture(_ accounts: CallingAccounts) {
        lock.withLock { view = accounts; notify() }
    }
    #endif
}
