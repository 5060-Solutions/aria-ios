import AriaKit
import Foundation
import PushKit

/// Handles VoIP push notifications via PushKit.
///
/// When a push arrives, iOS wakes the app and we must immediately
/// report an incoming call to CallKit (iOS 13+ requirement).
/// Whether a push's `gateway_url` names the gateway this device registered
/// with: HTTPS, and the same host and port as the configured URL.
func isTrustedGatewayURL(_ pushed: String, configured: String) -> Bool {
    guard let pushedURL = URLComponents(string: pushed),
          let configuredURL = URLComponents(string: configured),
          pushedURL.scheme?.lowercased() == "https",
          configuredURL.scheme?.lowercased() == "https",
          let pushedHost = pushedURL.host?.lowercased(), !pushedHost.isEmpty,
          let configuredHost = configuredURL.host?.lowercased(), !configuredHost.isEmpty,
          pushedURL.user == nil, pushedURL.password == nil else {
        return false
    }
    return pushedHost == configuredHost && (pushedURL.port ?? 443) == (configuredURL.port ?? 443)
}

/// The call a VoIP push announces.
struct IncomingPush: Equatable {
    let callToken: String
    let callerUri: String
    let callerName: String?
    let gatewayUrl: String
    /// `X-Aria-Move` of the PBX's INVITE, when the call is a move of one of
    /// the user's calls to a device. The gateway passes it as `moveId`.
    var moveId: String? = nil
    /// The device the call is moving from, when the gateway says (`moveFrom`).
    var moveFrom: String? = nil
    /// `X-Aria-Hold-Return`: the Hold for me wait whose far party is back.
    var holdReturnId: String? = nil
    /// `X-Aria-Hold-Return-Name`: who is back.
    var holdReturnName: String? = nil
    /// `returning` (`X-Aria-Returning`): the PBX is ringing the user's own
    /// call back to them after a move failed. Any value counts.
    var returning: Bool = false
    /// `originateId` and `originateTo`: the call is one this user asked this
    /// phone to place (`X-Aria-Originate`). Only a well-formed pair counts;
    /// anything else is an ordinary call. The push alone never places a call:
    /// see `OriginatePoller`.
    var originate: OriginateTarget? = nil
    /// `callerVerification`: the PBX's verdict on a carrier call's caller ID.
    var callerVerification: CallerVerification? = nil

    enum Rejection: Error, Equatable {
        /// No call token: there is no call to fetch.
        case missingCallToken
        /// Not signed in, so there is no gateway to fetch it from.
        case noConfiguredGateway
        /// The payload names a gateway other than the one registered with.
        case untrustedGateway
    }

    /// Parse a push payload.
    ///
    /// The push gateway sends camelCase keys (`callToken`, `callerUri`,
    /// `callerName`) and no gateway URL; snake_case is accepted as a fallback,
    /// as the Android client does. A missing gateway URL means the configured
    /// gateway. A payload that does name one must name the configured one —
    /// anything else is not fetched.
    static func parse(_ payload: [AnyHashable: Any], configuredGateway: String) -> Result<IncomingPush, Rejection> {
        func string(_ keys: String...) -> String? {
            for key in keys {
                if let value = payload[key] as? String, !value.isEmpty {
                    return value
                }
            }
            return nil
        }

        guard let callToken = string("callToken", "call_token") else {
            return .failure(.missingCallToken)
        }
        guard !configuredGateway.isEmpty else {
            return .failure(.noConfiguredGateway)
        }

        let gatewayUrl: String
        if let pushed = string("gatewayUrl", "gateway_url") {
            guard isTrustedGatewayURL(pushed, configured: configuredGateway) else {
                return .failure(.untrustedGateway)
            }
            gatewayUrl = pushed
        } else {
            gatewayUrl = configuredGateway
        }

        // An originate push names the request and the number, both well
        // formed; anything else is an ordinary call.
        let originate = OriginateMarkerRules.target(
            id: string("originateId", "originate_id"),
            to: string("originateTo", "originate_to")
        )

        return .success(IncomingPush(
            callToken: callToken,
            callerUri: string("callerUri", "caller_uri") ?? "Unknown",
            callerName: string("callerName", "caller_name"),
            gatewayUrl: gatewayUrl,
            moveId: string("moveId", "move_id"),
            moveFrom: string("moveFrom", "move_from"),
            holdReturnId: string("holdReturnId", "hold_return_id"),
            holdReturnName: string("holdReturnName", "hold_return_name"),
            returning: string("returning") != nil,
            originate: originate,
            callerVerification: CallerVerification.parse(payload)
        ))
    }
}

/// The APNs device token as the lowercase hex the gateway expects.
enum ApnsToken {
    static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }
}

class PushHandler: NSObject, PKPushRegistryDelegate {
    static let shared = PushHandler()

    /// The current VoIP push token (hex-encoded).
    @Published var pushToken: String?

    private override init() {
        super.init()
    }

    // MARK: - PKPushRegistryDelegate

    func pushRegistry(
        _ registry: PKPushRegistry,
        didUpdate pushCredentials: PKPushCredentials,
        for type: PKPushType
    ) {
        guard type == .voIP else { return }

        let token = pushCredentials.token
            .map { String(format: "%02x", $0) }
            .joined()

        // Do not log the VoIP push token.
        guard token != pushToken else { return }
        pushToken = token

        // Persist it and tell the gateway, so pushes follow the new token.
        SipEngineManager.shared.updatePushToken(token)
    }

    func pushRegistry(
        _ registry: PKPushRegistry,
        didInvalidatePushTokenFor type: PKPushType
    ) {
        guard type == .voIP else { return }
        AppLog.shared.log("app", "VoIP push token invalidated")
        pushToken = nil
        SipEngineManager.shared.pushTokenInvalidated()
    }

    func pushRegistry(
        _ registry: PKPushRegistry,
        didReceiveIncomingPushWith payload: PKPushPayload,
        for type: PKPushType,
        completion: @escaping () -> Void
    ) {
        guard type == .voIP else {
            completion()
            return
        }

        receiveCall(payload.dictionaryPayload, completion: completion)
    }

    /// Resolve the destination and report it to CallKit synchronously, before
    /// restoring any engine or fetching the offer over the network.
    func receiveCall(_ data: [AnyHashable: Any], completion: @escaping () -> Void) {
        // Do not log the full push payload — it contains the call token.
        AppLog.shared.log("app", "Received VoIP push")

        // Never choose an incoming line from the current outbound selection.
        // A stale or foreign device still gets the mandatory CallKit report.
        let lines = PhoneLines.shared
        guard let recipient = lines.snapshot.recipient(data) else {
            CallManager.shared.reportAndEndInvalidPush(completion: completion)
            return
        }
        let configuredGateway = lines.gateway(for: recipient)
        let parsed: IncomingPush
        switch IncomingPush.parse(data, configuredGateway: configuredGateway) {
        case .success(let push):
            parsed = push
        case .failure(let rejection):
            AppLog.shared.log("app", "Rejected VoIP push: \(rejection)")
            // MUST report a call to CallKit even on failure (iOS 13+)
            CallManager.shared.reportAndEndInvalidPush(completion: completion)
            return
        }

        let callToken = parsed.callToken
        guard lines.bindIncoming(token: callToken, recipient: recipient) else {
            CallManager.shared.reportAndEndInvalidPush(completion: completion)
            return
        }
        let callerUri = parsed.callerUri
        let callerName = parsed.callerName
        let gatewayUrl = parsed.gatewayUrl

        let pushPayload = PushCallPayload(
            callToken: callToken,
            callerUri: callerUri,
            callerName: callerName,
            gatewayUrl: gatewayUrl
        )

        // Report incoming call to CallKit — synchronously, before any async
        // work, as PushKit requires.
        let uuid = UUID()
        CallManager.shared.reportPushIncomingCall(
            uuid: uuid,
            callToken: callToken,
            callerUri: callerUri,
            callerName: callerName,
            moveId: parsed.moveId,
            moveFrom: parsed.moveFrom,
            holdReturnId: recipient.primary ? parsed.holdReturnId : nil,
            holdReturnName: parsed.holdReturnName,
            returning: parsed.returning,
            originate: parsed.originate,
            callerVerification: parsed.callerVerification
        ) { error in
            guard error == nil else {
                completion()
                return
            }
            // The far party is back: have the socket and the open waits on
            // their way, so the transcript and the ring reason arrive.
            if recipient.primary, parsed.holdReturnId != nil {
                Task { @MainActor in await HoldForMeModel.shared.ensureListening() }
            }

            // Fetch the full call offer from the gateway. On a cold launch
            // the engine does not exist yet, so build and register it first —
            // only after CallKit has the call, as PushKit requires.
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try SipEngineManager.shared.ensureReady(for: callToken)
                    let offer = try SipEngineManager.shared.handlePushNotification(
                        payload: pushPayload
                    )
                    DispatchQueue.main.async {
                        CallManager.shared.offerReceived(offer)
                        completion()
                    }
                } catch {
                    AppLog.shared.log("app", "Failed to handle push notification: \(error)")
                    DispatchQueue.main.async {
                        CallManager.shared.offerFetchFailed(uuid: uuid, error: error)
                        completion()
                    }
                }
            }
        }
    }
}
