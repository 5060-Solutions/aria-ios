import AriaKit
import Foundation

/// Removes the Apple Watch's PBX device, and keeps trying until the PBX says
/// it is gone.
///
/// Unpair, account switch, watch switch and sign-out each `enqueue` a removal
/// and attempt it at once; the UI never waits for it. A removal that has to be
/// retried stays in `PendingDeviceRemovals` (device id and account identity
/// only) and is attempted again after 2, 10 and 30 seconds, and on every
/// foreground and network change (`retryAll`).
///
/// A retry may use only the JWT of the account the removal belongs to: the
/// signed-in session when that account is signed in; for a sign-out, the JWT
/// captured then, kept in memory for the in-session attempts and never
/// stored. Otherwise the entry waits for the same account to sign in again.
@MainActor
final class WatchRemovalQueue {
    struct Backend {
        /// Through `PbxSession`: a 401 logs in again once.
        var signedIn: (_ deviceId: String, _ apiUrl: String) async throws -> UnregisterOutcome
        /// With a JWT captured at sign-out.
        var captured: (_ deviceId: String, _ jwt: String, _ apiUrl: String) async throws -> UnregisterOutcome
    }

    static let backoff: [TimeInterval] = [2, 10, 30]

    private let store: PendingDeviceRemovals
    private let signedInAccount: () -> AccountIdentity?
    private let backend: Backend
    private let after: (TimeInterval, @escaping @MainActor () -> Void) -> Void
    private var inFlight: [String: Task<Void, Never>] = [:]
    /// Never persisted.
    private var capturedJwts: [String: String] = [:]
    private var attempts: [String: Int] = [:]

    init(store: PendingDeviceRemovals, signedInAccount: @escaping () -> AccountIdentity?, backend: Backend,
         after: @escaping (TimeInterval, @escaping @MainActor () -> Void) -> Void) {
        self.store = store
        self.signedInAccount = signedInAccount
        self.backend = backend
        self.after = after
    }

    /// The account signed in now, if any.
    var currentAccount: AccountIdentity? { signedInAccount() }

    /// Queue the removal of `deviceId` for `account` and try it now.
    func enqueue(deviceId: String, account: AccountIdentity, capturedJwt: String? = nil) {
        store.add(PendingDeviceRemoval(deviceId: deviceId, account: account))
        if let capturedJwt, !capturedJwt.isEmpty { capturedJwts[deviceId] = capturedJwt }
        attempts[deviceId] = 0
        start(deviceId, mayUseCapturedJwt: true)
    }

    /// The app came to the foreground or the network changed.
    func retryAll() {
        for entry in store.entries {
            attempts[entry.deviceId] = 0
            start(entry.deviceId, mayUseCapturedJwt: false)
        }
    }

    /// Waits for the attempts under way.
    func idle() async {
        while let task = inFlight.values.first { await task.value }
    }

    /// `mayUseCapturedJwt` is true for the first attempt and the backoff
    /// timers, which are the in-session attempts of a sign-out.
    private func start(_ deviceId: String, mayUseCapturedJwt: Bool) {
        guard inFlight[deviceId] == nil, let entry = store.entries.first(where: { $0.deviceId == deviceId })
        else { return }
        inFlight[deviceId] = Task { [weak self] in
            await self?.attempt(entry, mayUseCapturedJwt: mayUseCapturedJwt)
            self?.inFlight[deviceId] = nil
        }
    }

    private func attempt(_ entry: PendingDeviceRemoval, mayUseCapturedJwt: Bool) async {
        let id = entry.deviceId
        let outcome: UnregisterOutcome
        do {
            if signedInAccount() == entry.account {
                capturedJwts[id] = nil
                outcome = try await backend.signedIn(id, entry.account.apiUrl)
            } else if mayUseCapturedJwt, let jwt = capturedJwts[id] {
                outcome = try await backend.captured(id, jwt, entry.account.apiUrl)
            } else {
                return
            }
        } catch PbxSessionError.notSignedIn {
            return
        } catch PbxApiClient.ApiError.httpError(let code, _) where code == 401 {
            // No session to renew: wait for the account to sign in again.
            capturedJwts[id] = nil
            return
        } catch {
            schedule(id)
            return
        }
        switch outcome {
        case .removed:
            finish(id)
        case .rejected(let status):
            AppLog.shared.log("Watch", "Removing the watch was refused (\(status))")
            finish(id)
        case .retry:
            schedule(id)
        }
    }

    private func finish(_ deviceId: String) {
        store.remove(deviceId: deviceId)
        capturedJwts[deviceId] = nil
        attempts[deviceId] = nil
    }

    private func schedule(_ deviceId: String) {
        let done = attempts[deviceId] ?? 0
        guard done < Self.backoff.count else {
            // Spent: a foreground or a network change starts over.
            capturedJwts[deviceId] = nil
            return
        }
        attempts[deviceId] = done + 1
        after(Self.backoff[done]) { [weak self] in self?.start(deviceId, mayUseCapturedJwt: true) }
    }
}

extension WatchRemovalQueue {
    /// The app's queue: pending entries in UserDefaults, the PBX through
    /// `PbxSession`, timers on `Task.sleep`.
    static let live = WatchRemovalQueue(
        store: PendingDeviceRemovals(key: "watch.pendingRemovals"),
        signedInAccount: {
            let account = AccountSettings.load()
            guard account.isProvisioned, !account.apiUrl.isEmpty else { return nil }
            return account.watchIdentity
        },
        backend: Backend(
            signedIn: { deviceId, apiUrl in
                try await PbxSession.shared.authorized {
                    try await PbxApiClient(baseUrl: apiUrl).unregisterDevice(jwt: $0, deviceId: deviceId)
                }
            },
            captured: { deviceId, jwt, apiUrl in
                try await PbxApiClient(baseUrl: apiUrl).unregisterDevice(jwt: jwt, deviceId: deviceId)
            }),
        after: { delay, run in
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                run()
            }
        })
}

extension AccountSettings {
    /// Who this account is, for pairing a pending removal with it.
    var watchIdentity: AccountIdentity {
        AccountIdentity(apiUrl: apiUrl, tenantDomain: domain, extensionNumber: username)
    }
}
