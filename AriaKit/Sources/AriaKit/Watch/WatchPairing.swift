import Foundation

// MARK: - Messages

/// The `kind` of a WatchConnectivity message. Messages are property-list
/// dictionaries: `["kind": <raw value>, "body": <JSON Data>]`.
public enum WatchMessageKind: String {
    case pair
    case pairResult = "pair-result"
    case signedOut = "signed-out"
    /// The unpaired watch app asks the iPhone to offer setup. Never pairs by
    /// itself: the person still taps Set Up on the iPhone.
    case setupRequest = "setup-request"
    /// The phone's own outcomes for calls the PBX lists (`WatchRecentOutcomes`).
    case recentOutcomes = "recent-outcomes"
}

private let kindKey = "kind"
private let bodyKey = "body"
/// Key of the phone's application context: `["pairing": <JSON Data>]`.
private let contextKey = "pairing"

func makeEncoder() -> JSONEncoder {
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    return encoder
}

func makeDecoder() -> JSONDecoder {
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    return decoder
}

func encodeMessage<T: Encodable>(_ kind: WatchMessageKind, _ value: T) throws -> [String: Any] {
    [kindKey: kind.rawValue, bodyKey: try makeEncoder().encode(value)]
}

func decodeMessage<T: Decodable>(_ kind: WatchMessageKind, _ message: [String: Any], as type: T.Type) -> T? {
    guard message[kindKey] as? String == kind.rawValue,
          let data = message[bodyKey] as? Data else { return nil }
    return try? makeDecoder().decode(type, from: data)
}

// MARK: - Setup request

/// Sent by the watch with `sendMessage` while it is unpaired and the iPhone is
/// reachable: `["kind": "setup-request"]`, nothing else.
public enum WatchSetupRequest {
    public static func message() -> [String: Any] {
        [kindKey: WatchMessageKind.setupRequest.rawValue]
    }

    public static func isRequest(_ message: [String: Any]) -> Bool {
        message[kindKey] as? String == WatchMessageKind.setupRequest.rawValue
    }
}

// MARK: - Account payload

/// What the phone hands the watch when pairing. Holds the SIP password, so it
/// redacts it from `description`, `debugDescription` and `dump`.
public struct WatchAccountPayload: Codable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public static let version = 1

    public let version: Int
    public let generation: Int64
    public let apiUrl: String
    public let tenantDomain: String
    public let extensionNumber: String
    public let sipPassword: String
    public let sipDomain: String
    public let sipRegistrar: String?
    public let sipTransport: String
    public let sipPort: Int
    public let displayName: String
    public let voicemailNumber: String?

    public init(
        version: Int = WatchAccountPayload.version, generation: Int64, apiUrl: String,
        tenantDomain: String, extensionNumber: String, sipPassword: String, sipDomain: String,
        sipRegistrar: String?, sipTransport: String, sipPort: Int, displayName: String,
        voicemailNumber: String?
    ) {
        self.version = version
        self.generation = generation
        self.apiUrl = apiUrl
        self.tenantDomain = tenantDomain
        self.extensionNumber = extensionNumber
        self.sipPassword = sipPassword
        self.sipDomain = sipDomain
        self.sipRegistrar = sipRegistrar
        self.sipTransport = sipTransport
        self.sipPort = sipPort
        self.displayName = displayName
        self.voicemailNumber = voicemailNumber
    }

    public var description: String {
        "WatchAccountPayload(v\(version), generation: \(generation), extension: \(extensionNumber)@\(tenantDomain), password: <redacted>)"
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror {
        Mirror(self, children: [
            "version": version, "generation": generation, "apiUrl": apiUrl,
            "tenantDomain": tenantDomain, "extensionNumber": extensionNumber,
            "sipPassword": "<redacted>", "sipDomain": sipDomain,
            "sipRegistrar": sipRegistrar as Any, "sipTransport": sipTransport,
            "sipPort": sipPort, "displayName": displayName,
            "voicemailNumber": voicemailNumber as Any,
        ], displayStyle: .struct)
    }

    /// Same account: apiUrl, tenantDomain and extensionNumber equal.
    public func sameAccount(as other: WatchAccountPayload) -> Bool {
        apiUrl == other.apiUrl && tenantDomain == other.tenantDomain
            && extensionNumber == other.extensionNumber
    }

    public func message() throws -> [String: Any] {
        try encodeMessage(.pair, self)
    }

    /// Nil for another kind, bad JSON, a blank required field, an unsupported
    /// transport, or an apiUrl/server that fails `isValidProvisioningDestination`.
    public static func from(message: [String: Any]) -> WatchAccountPayload? {
        guard let p = decodeMessage(.pair, message, as: WatchAccountPayload.self) else { return nil }
        let required = [p.apiUrl, p.tenantDomain, p.extensionNumber, p.sipPassword, p.sipDomain]
        guard required.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
              isValidTransport(p.sipTransport),
              isValidProvisioningDestination(apiUrl: p.apiUrl, server: p.sipRegistrar ?? p.sipDomain)
        else { return nil }
        return p
    }
}

// MARK: - Result

public enum WatchPairError: String, Codable {
    case platformUnsupported = "platform_unsupported"
    case signInFailed = "sign_in_failed"
    case network
    case rejected
}

/// The watch's answer to a `pair` message.
public struct WatchPairResult: Codable, Equatable {
    public let generation: Int64
    public let deviceId: String?
    public let error: WatchPairError?

    public init(generation: Int64, deviceId: String?, error: WatchPairError?) {
        self.generation = generation
        self.deviceId = deviceId
        self.error = error
    }

    public func message() throws -> [String: Any] {
        try encodeMessage(.pairResult, self)
    }

    public static func from(message: [String: Any]) -> WatchPairResult? {
        decodeMessage(.pairResult, message, as: WatchPairResult.self)
    }
}

// MARK: - Pairing state

/// The phone's applicationContext: the latest pairing state wins. The context
/// is `["pairing": <JSON Data>]` (no "kind"); the signed-out message is the
/// regular `["kind": "signed-out", "body": ...]` form.
public struct WatchPairingState: Codable, Equatable {
    public let generation: Int64
    public let paired: Bool

    public init(generation: Int64, paired: Bool) {
        self.generation = generation
        self.paired = paired
    }

    public func context() throws -> [String: Any] {
        [contextKey: try makeEncoder().encode(self)]
    }

    public static func from(context: [String: Any]) -> WatchPairingState? {
        guard let data = context[contextKey] as? Data else { return nil }
        return try? makeDecoder().decode(WatchPairingState.self, from: data)
    }

    public func signedOutMessage() throws -> [String: Any] {
        try encodeMessage(.signedOut, self)
    }

    public static func fromSignedOut(message: [String: Any]) -> WatchPairingState? {
        decodeMessage(.signedOut, message, as: WatchPairingState.self)
    }
}

// MARK: - Ordering rules

public enum WatchPairingRules {
    public static func nextGeneration(previous: Int64, nowMillis: Int64) -> Int64 {
        max(previous + 1, nowMillis)
    }

    /// A pair is newer than the last unpair and than the account held now:
    /// a late or replayed one never rolls the held account back.
    public static func accept(_ payload: WatchAccountPayload, lastUnpairedGeneration: Int64,
                              heldGeneration: Int64? = nil) -> Bool {
        payload.version == WatchAccountPayload.version && payload.generation > lastUnpairedGeneration
            && payload.generation > (heldGeneration ?? 0)
    }

    public static func mustWipe(_ state: WatchPairingState, heldGeneration: Int64?) -> Bool {
        guard !state.paired else { return false }
        guard let held = heldGeneration else { return true }
        return state.generation >= held
    }

    public static func needsWipeBefore(_ incoming: WatchAccountPayload, held: WatchAccountPayload?) -> Bool {
        guard let held else { return false }
        return !incoming.sameAccount(as: held)
    }
}
