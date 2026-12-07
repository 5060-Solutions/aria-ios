import Foundation

/// What `POST /api/v1/devices/unregister` came to.
public enum UnregisterOutcome: Equatable, Sendable {
    /// 204, or 404 (already gone): nothing more to do.
    case removed
    /// The server now always answers 204, so this covers a transport failure,
    /// an older server (502, the gateway was unreachable and nothing changed),
    /// another server error, a status the PBX does not document, or no answer:
    /// try again later.
    case retry
    /// 400 or 422: the PBX will never accept this request. Drop it.
    case rejected(status: Int)
}

/// Who an account is, for telling accounts apart. Never holds a secret.
public struct AccountIdentity: Codable, Equatable, Sendable {
    public let apiUrl: String
    public let tenantDomain: String
    public let extensionNumber: String

    public init(apiUrl: String, tenantDomain: String, extensionNumber: String) {
        self.apiUrl = apiUrl
        self.tenantDomain = tenantDomain
        self.extensionNumber = extensionNumber
    }
}

extension WatchAccountPayload {
    /// Who this account is, without the password.
    public var identity: AccountIdentity {
        AccountIdentity(apiUrl: apiUrl, tenantDomain: tenantDomain, extensionNumber: extensionNumber)
    }
}

/// A watch device the PBX has not confirmed removed yet. Holds no JWT and no
/// password: a retry needs a session for `account`.
public struct PendingDeviceRemoval: Codable, Equatable, Sendable {
    public let deviceId: String
    public let account: AccountIdentity

    public init(deviceId: String, account: AccountIdentity) {
        self.deviceId = deviceId
        self.account = account
    }
}

/// The removals still owed, kept in UserDefaults under `key` so they survive
/// a relaunch.
public struct PendingDeviceRemovals {
    private let defaults: UserDefaults
    private let key: String

    public init(defaults: UserDefaults = .standard, key: String) {
        self.defaults = defaults
        self.key = key
    }

    public var entries: [PendingDeviceRemoval] {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([PendingDeviceRemoval].self, from: $0) } ?? []
    }

    /// Adds `entry`, replacing one for the same device.
    public func add(_ entry: PendingDeviceRemoval) {
        save(entries.filter { $0.deviceId != entry.deviceId } + [entry])
    }

    public func remove(deviceId: String) {
        save(entries.filter { $0.deviceId != deviceId })
    }

    /// Keeps only the entries `isKept` accepts.
    public func prune(keeping isKept: (PendingDeviceRemoval) -> Bool) {
        save(entries.filter(isKept))
    }

    private func save(_ list: [PendingDeviceRemoval]) {
        if list.isEmpty {
            defaults.removeObject(forKey: key)
        } else {
            defaults.set(try? JSONEncoder().encode(list), forKey: key)
        }
    }
}
