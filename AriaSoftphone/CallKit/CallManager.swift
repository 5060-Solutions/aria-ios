import AriaKit
import Foundation
import CallKit
import AVFoundation
import UIKit

/// Manages CallKit integration and call lifecycle.
///
/// Up to two calls at once (call waiting): at most one is connected and off
/// hold, which the core enforces by holding the others whenever a call
/// connects or is resumed. Each call is tracked under its CallKit UUID, and
/// engine events are routed to it by the engine's call id.
///
/// All state is mutated on the main queue: the provider delegate runs there,
/// and engine callbacks and background work hop back to it.
class CallManager: NSObject, ObservableObject {
    static let shared = CallManager()

    /// Every call this phone has, oldest first.
    @Published private(set) var registry = CallRegistry() {
        // Every change to the calls passes here, so no single path has to
        // remember to stop ringback.
        didSet {
            let calls = registry.calls
            ringback.update(shouldPlay: RingbackPolicy.shouldPlay(calls))
            SipEngineManager.shared.audioBridge.setCaptureEnabled(calls.contains {
                $0.isConnected && !$0.isOnHold && $0.state != .ended && $0.originate == nil
            })
        }
    }
    /// The ringback tone for an outgoing call that is ringing. Main queue only.
    private lazy var ringback = RingbackController(output: SipEngineManager.shared.audioBridge)
    /// Set when a connected call was lost with the connection (its gateway
    /// instance died): the UI shows "Call dropped — connection lost".
    @Published var droppedCallNotice: DroppedCallNotice?
    /// Set when a call the user asked this phone to place could not be.
    @Published var originateFailedNotice: OriginateFailedNotice?
    /// A call ended because Require Encryption is on and its media was plain.
    @Published var encryptionRefusedNotice: EncryptionRefusedNotice?
    /// Set when the PBX released the call into a Hold for me wait: the UI
    /// shows "Holding for you" (not an error).
    @Published var heldForYouNotice: HeldForYouNotice?

    /// Whether audio is currently going to the built-in speaker. Follows the
    /// actual route, so it is also right after a change from Control Centre
    /// or a Bluetooth device connecting.
    @Published private(set) var isSpeakerOn = false

    /// The call the call screen shows; see `CallRegistry.foreground`.
    var activeCall: ActiveCall? { registry.foreground }

    /// The calls other than `activeCall`, oldest first.
    var otherCalls: [ActiveCall] { registry.background }

    private let provider: CXProvider
    /// Sees each update reported to CallKit for an incoming call; tests
    /// record it to read the name the system would show.
    var onIncomingReport: ((CXCallUpdate) -> Void)?
    /// A hold-return ring ended here unanswered (declined, missed, or the
    /// PBX stopped ringing); given the wait's id. Brings the Hold for me card
    /// and Live Activity up to date; tests record it.
    var onUnansweredHoldReturn: (String) -> Void = { _ in HoldForMeModel.reconcileAfterUnansweredRing() }
    private let callController = CXCallController()
    /// The name last given to CallKit for each ringing hold-return call, so
    /// a relabel is reported once.
    private var holdReturnKitNames: [UUID: String] = [:]

    /// Tokens of incoming calls that have ended here (declined, missed,
    /// answered and hung up, refused as busy). A repeat push or a late
    /// `onIncomingCall` for one of these is stale and must not ring again.
    private var finishedTokens = RecentTokens(capacity: 64)

    /// The calls CallKit believes are on hold: those whose last fulfilled
    /// `CXSetHeldCallAction` held them. When the core holds or resumes a call
    /// on its own, this differs from the call's state until CallKit is told.
    private var callKitHeld: Set<UUID> = []
    private var holdSyncScheduled = false

    /// "Move here" pulls in flight, by call: told how each attempt ended.
    private var pullCompletions: [UUID: (PullAttempt) -> Void] = [:]

    /// An accept whose result is unknown: the core reports Ended and then
    /// hangs up or rejects the call itself.
    static func acceptOutcomeUnknown(_ error: Error) -> Bool {
        switch error as? MobileError {
        case .Timeout, .NetworkError: return true
        default: return false
        }
    }

    static func isCancellation(_ error: Error) -> Bool {
        if case MobileError.Cancelled = error { return true }
        return false
    }

    private override init() {
        let config = CXProviderConfiguration()
        config.supportsVideo = true
        // Two calls: in separate groups (one talking, one held), or merged
        // into one group as a local three-way conference.
        config.maximumCallsPerCallGroup = CallRegistry.maximumCalls
        config.maximumCallGroups = CallRegistry.maximumCalls
        config.supportedHandleTypes = [.phoneNumber, .generic]
        config.iconTemplateImageData = UIImage(named: "CallKitIcon")?.pngData()

        provider = CXProvider(configuration: config)
        super.init()
        provider.setDelegate(self, queue: DispatchQueue.main)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(audioRouteChanged),
            name: AVAudioSession.routeChangeNotification,
            object: nil
        )
    }

    // MARK: - Audio Route

    /// Send call audio to the speaker, or back to the default route.
    func setSpeaker(_ on: Bool) {
        #if DEBUG
        if FixtureMode.isActive { isSpeakerOn = on; return }
        #endif
        do {
            try AVAudioSession.sharedInstance().overrideOutputAudioPort(on ? .speaker : .none)
        } catch {
            AppLog.shared.log("app", "Failed to change audio route: \(error)")
        }
        refreshAudioRoute()
    }

    @objc private func audioRouteChanged(_ notification: Notification) {
        DispatchQueue.main.async { self.refreshAudioRoute() }
    }

    private func refreshAudioRoute() {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        isSpeakerOn = outputs.contains { $0.portType == .builtInSpeaker }
    }

    /// The waits are known (or have changed): a ringing hold-return call
    /// rung for anything other than a person (Rejoin now, the maximum wait)
    /// loses "They're back" on the system's incoming screen. The push carries
    /// no ring reason, so the first report cannot know.
    func relabelHoldReturnRings(waits: [String: HoldWait]) {
        let ringing = registry.calls.filter { $0.state == .incoming && $0.holdReturnId != nil }
        holdReturnKitNames = holdReturnKitNames.filter { entry in ringing.contains { $0.uuid == entry.key } }
        for call in ringing {
            guard let id = call.holdReturnId else { continue }
            let name = HoldReturnRing(wait: waits[id]).callKitName(
                holdReturnName: call.holdReturnName, callerName: call.remoteName, callerUri: call.remoteUri)
            guard holdReturnKitNames[call.uuid] != name else { continue }
            holdReturnKitNames[call.uuid] = name
            let update = Self.callUpdate(remoteUri: call.callbackURI ?? "", remoteName: call.namedForCallKit(name))
            onIncomingReport?(update)
            provider.reportCall(with: call.uuid, updated: update)
        }
    }

    // MARK: - Incoming Call (from push notification)

    /// What every call can do, for both directions. Holding has to be
    /// declared: CallKit fails a hold (and so a transaction that holds one
    /// call to start or answer another) on a call that does not support it.
    /// Grouping is a merge into the core's local conference, ungrouping a
    /// split; CallKit offers them only while there is a second call.
    static func callUpdate(remoteUri: String, remoteName: String?, incoming: Bool = true) -> CXCallUpdate {
        let update = CXCallUpdate()
        // Recents hands the handle back to us to dial. Stripping the host
        // from it could call a different person at the same extension.
        if incoming {
            let caller = IncomingCaller(remoteUri, name: remoteName)
            if let uri = caller.callbackURI { update.remoteHandle = CXHandle(type: .generic, value: uri) }
            update.localizedCallerName = caller.title
        } else {
            update.remoteHandle = CXHandle(type: .generic, value: remoteUri)
            update.localizedCallerName = remoteName ?? remoteUri
        }
        update.hasVideo = false
        update.supportsGrouping = true
        update.supportsUngrouping = true
        update.supportsHolding = true
        update.supportsDTMF = true
        return update
    }

    /// Report an incoming call to CallKit.
    private func reportIncomingCall(
        uuid: UUID,
        callerUri: String,
        callerName: String?,
        completion: @escaping (Error?) -> Void
    ) {
        let update = Self.callUpdate(remoteUri: callerUri, remoteName: callerName)
        onIncomingReport?(update)

        provider.reportNewIncomingCall(with: uuid, update: update) { error in
            if let error = error {
                AppLog.shared.log("app", "Failed to report incoming call: \(error)")
            }
            DispatchQueue.main.async { completion(error) }
        }
    }

    /// Report a call announced by a VoIP push.
    ///
    /// Call synchronously from the PushKit delegate, before any async work:
    /// PushKit terminates an app that does not report a call for every push.
    /// The completion runs on the main queue with an error if the call was
    /// not taken (CallKit refused it, it duplicates a known call, or there is
    /// no room for it: two calls, or one still ringing or being set up);
    /// only on `nil` should the offer be fetched.
    ///
    /// A call that arrives while another is up is reported like any other:
    /// CallKit offers the user Hold & Accept, End & Accept or Decline.
    func reportPushIncomingCall(
        uuid: UUID,
        callToken: String,
        callerUri: String,
        callerName pushedName: String?,
        moveId: String? = nil,
        moveFrom: String? = nil,
        holdReturnId: String? = nil,
        holdReturnName: String? = nil,
        returning: Bool = false,
        originate: OriginateTarget? = nil,
        callerVerification: CallerVerification? = nil,
        completion: @escaping (Error?) -> Void
    ) {
        // A call the user asked another device to place rings here so this
        // phone can place it: the number is the party, and the ring says
        // whose call it is. It is never answered for the user.
        if let originate {
            reportOriginatePush(uuid: uuid, callToken: callToken, target: originate, completion: completion)
            return
        }
        // The address book's name for the number when the push has none:
        // an in-memory lookup, so the report stays synchronous.
        let lineID = PhoneLines.shared.route(callToken)
        let identity = IncomingCaller(callerUri, name: pushedName)
        let resolvedName: String?
        if let number = identity.number {
            resolvedName = CallerNames.shared.resolve(uri: number, current: identity.name, lineID: lineID)
        } else {
            resolvedName = identity.title
        }
        // The PBX's INVITE of a call moved to a device: one this phone asked
        // for is answered at once; any other rings, labelled with where the
        // call comes from.
        let accounts = PhoneLines.shared.snapshot
        let move = lineID == nil ? moveId.flatMap { PendingMoveStore.shared.consume(moveId: $0) } : nil
        let callerName: String? = (move == nil && moveId != nil)
            ? CallMoveLabel.unrequested(name: resolvedName ?? identity.title,
                                        from: IncomingCaller(callerUri, name: moveFrom).name)
            : resolvedName
        // Keep a language-independent privacy marker in app state. A localized
        // title or a title with a line suffix would no longer identify a private
        // caller when the call later ends or the language changes.
        let storedName = identity.isWithheld ? "Anonymous" : callerName
        let comingBack = returning && holdReturnId == nil && moveId == nil
        let ringName: String?
        if holdReturnId != nil {
            // The far party of a Hold for me wait is back: say so on the
            // system's incoming screen. The push is authoritative, so this
            // does not wait for the feature flag or the offer.
            ringName = HoldReturnLabel.callKitName(
                holdReturnName: holdReturnName, callerName: storedName, callerUri: callerUri)
        } else if comingBack {
            // A call coming back after a failed move says so; the caller is
            // the far party, named as usual.
            ringName = ReturningCallLabel.callKitName(name: callerName ?? identity.title)
        } else {
            ringName = callerName ?? identity.title
        }
        // The PBX's caller verification, when the user turned it on: CallKit
        // has one line for the caller, so the verdict follows the name.
        let verifiedName = CallerVerificationSetting.callKitName(
            ringName, uri: callerUri, verification: callerVerification,
            enabled: CallerVerificationSetting.isEnabled()
        )
        let kitName = IncomingCaller.notificationTitle(verifiedName ?? identity.title,
                                                        line: accounts.incomingLabel(for: lineID))
        switch IncomingPushTriage.decide(
            callToken: callToken,
            calls: registry.calls,
            finishedTokens: finishedTokens
        ) {
        case .duplicate:
            // A redelivered push for a call already ringing (or one that
            // has ended). PushKit still needs a report, so report a call and
            // end it at once — without touching the real one or history.
            reportIncomingCall(uuid: uuid, callerUri: identity.callbackURI ?? "", callerName: kitName) { [weak self] error in
                if error == nil {
                    self?.provider.reportCall(with: uuid, endedAt: Date(), reason: .failed)
                }
                completion(CallManagerError.duplicate)
            }

        case .busy:
            // Two calls already (the core refuses a third), or one still
            // being set up: decline it rather than ring a call that cannot
            // be answered properly. It is still reported first, as PushKit
            // requires, then ended.
            finishedTokens.insert(callToken)
            // Labeled only when the user is on another call: one up (held
            // or not), being placed, or a Move here pull. A call that only
            // rings in beside it (two callers at once) leaves a plain miss.
            let onAnotherCall = Self.isOnAnotherCall(registry.calls)
            reportIncomingCall(uuid: uuid, callerUri: identity.callbackURI ?? "", callerName: kitName) { [weak self] error in
                guard let self = self else { return }
                if error == nil {
                    self.provider.reportCall(with: uuid, endedAt: Date(), reason: .unanswered)
                }
                // A round of a call coming back that was already filed
                // missed in the last ten minutes is not filed again.
                if !comingBack || ReturningCallLabel.missedNotices.claim(remoteUri: callerUri) {
                    // The PBX cannot CANCEL a device that answered busy, so
                    // this phone never learns whether someone else took it.
                    self.recordMissedCall(remoteUri: callerUri, remoteName: storedName,
                                          notify: holdReturnId == nil, onAnotherCall: onAnotherCall, lineID: lineID)
                }
                if let holdReturnId { self.onUnansweredHoldReturn(holdReturnId) }
                DispatchQueue.global(qos: .utility).async {
                    try? SipEngineManager.shared.ensureReady(for: callToken)
                    try? SipEngineManager.shared.rejectCall(callToken: callToken)
                    PhoneLines.shared.finish([callToken, "incoming-\(callToken)"])
                }
                completion(CallManagerError.busy)
            }

        case .accept:
            // Claim the slot now, not in the completion: a second push that
            // arrives before CallKit answers must see this call.
            var incoming = ActiveCall(
                uuid: uuid,
                callToken: callToken,
                remoteUri: callerUri,
                remoteName: storedName,
                direction: .inbound,
                state: .incoming
            )
            incoming.originalStartedAt = move?.callStartedAt
            incoming.movedFromLabel = move?.fromLabel
            incoming.holdReturnId = holdReturnId
            incoming.holdReturnName = identity.isWithheld ? nil : holdReturnName
            incoming.isReturning = comingBack
            incoming.callerVerification = callerVerification
            incoming.assignLine(lineID, accounts: accounts)
            registry.add(incoming)
            if holdReturnId != nil { holdReturnKitNames[uuid] = kitName }
            reportIncomingCall(uuid: uuid, callerUri: identity.callbackURI ?? "", callerName: kitName) { [weak self] error in
                guard let self = self else { return }
                if let error = error {
                    // CallKit refused it (Do Not Disturb, blocked caller):
                    // the call is not ours to ring.
                    self.registry.remove(uuid: uuid)
                    self.finishedTokens.insert(callToken)
                    PhoneLines.shared.finish([callToken, "incoming-\(callToken)"])
                    completion(error)
                    return
                }
                completion(nil)
                // A move this phone asked for: straight into the call, with
                // no ringing screen. PushKit obliges the app to report every
                // VoIP push as an *incoming* call, so it cannot be reported as
                // outgoing (`CXStartCallAction` + `reportOutgoingCall`) here:
                // that would be a second call for the same push. What is
                // possible is to answer in the same run loop turn the report
                // completes, with the caller named (not "Moving call"), so a
                // locked phone shows the system's incoming UI for an instant
                // at most and an unlocked one only the green call banner.
                if move != nil { self.answerCall(uuid: uuid) }
            }
        }
    }

    /// Report the push for a call the user asked another device to place
    /// (`X-Aria-Originate`). Apple requires every VoIP push to be reported as
    /// an incoming call at once, so it rings as one, named "Your call to
    /// <number>"; one tap answers it, and the app then shows an outgoing call
    /// to the number while the PBX dials it. Never answered silently.
    private func reportOriginatePush(
        uuid: UUID,
        callToken: String,
        target: OriginateTarget,
        completion: @escaping (Error?) -> Void
    ) {
        let destination = target.to
        let contactName = CallerNames.shared.resolve(uri: destination, current: nil, lineID: PhoneLines.shared.route(callToken))
        let lineID = PhoneLines.shared.route(callToken)
        let accounts = PhoneLines.shared.snapshot
        let name = OriginateLabel.callKitName(to: destination, name: contactName)
        let kitName = IncomingCaller.notificationTitle(name, line: accounts.incomingLabel(for: lineID))
        switch IncomingPushTriage.decide(callToken: callToken, calls: registry.calls, finishedTokens: finishedTokens) {
        case .duplicate:
            reportIncomingCall(uuid: uuid, callerUri: destination, callerName: kitName) { [weak self] error in
                if error == nil { self?.provider.reportCall(with: uuid, endedAt: Date(), reason: .failed) }
                completion(CallManagerError.duplicate)
            }
        case .busy:
            // No room for it: reported, then declined at the gateway so the
            // PBX stops ringing. It is the user's own call, not a missed one.
            finishedTokens.insert(callToken)
            reportIncomingCall(uuid: uuid, callerUri: destination, callerName: kitName) { [weak self] error in
                if error == nil { self?.provider.reportCall(with: uuid, endedAt: Date(), reason: .unanswered) }
                DispatchQueue.global(qos: .utility).async {
                    try? SipEngineManager.shared.ensureReady(for: callToken)
                    try? SipEngineManager.shared.rejectCall(callToken: callToken)
                    PhoneLines.shared.finish([callToken, "incoming-\(callToken)"])
                }
                completion(CallManagerError.busy)
            }
        case .accept:
            var incoming = ActiveCall(
                uuid: uuid,
                callToken: callToken,
                remoteUri: destination,
                remoteName: contactName,
                direction: .inbound,
                state: .incoming
            )
            incoming.originate = target
            incoming.assignLine(lineID, accounts: accounts)
            registry.add(incoming)
            reportIncomingCall(uuid: uuid, callerUri: destination, callerName: kitName) { [weak self] error in
                guard let self = self else { return }
                if let error = error {
                    self.registry.remove(uuid: uuid)
                    self.finishedTokens.insert(callToken)
                    PhoneLines.shared.finish([callToken, "incoming-\(callToken)"])
                    completion(error)
                    return
                }
                completion(nil)
            }
        }
    }

    /// Attach the offer fetched for a pushed call.
    func offerReceived(_ offer: CallOffer) {
        guard let call = registry.call(callToken: offer.callToken) else { return }
        // A call the PBX asked this phone to place: the offer must repeat the
        // push's marker exactly, or it is refused. It has no media, so
        // Require Encryption has nothing to judge.
        let offered = offer.originate.flatMap { OriginateMarkerRules.target(id: $0.id, to: $0.to) }
        if call.originate != nil || offer.originate != nil {
            guard OriginateGuard.offerMatches(pushed: call.originate, offered: offered) else {
                refuseOriginate(call)
                return
            }
            registry.modify(uuid: call.uuid) {
                $0.offer = offer
                $0.originateVerified = true
            }
            return
        }
        // Require Encryption: refuse an offer the core could only answer in
        // plain RTP, before anything is answered.
        if call.state == .incoming, EncryptionPolicy.isRequired(),
           !EncryptionPolicy.offerCanBeEncrypted(sdp: offer.sdpOffer) {
            refuseForEncryption(call, ringing: true)
            return
        }
        registry.modify(uuid: call.uuid) {
            $0.offer = offer
            // The offer confirms what the push said.
            if $0.lineID == nil, let id = offer.holdReturnId {
                $0.holdReturnId = id
                $0.holdReturnName = offer.holdReturnName ?? $0.holdReturnName
                // Already answered before the offer arrived: the window runs
                // from the connect.
                if $0.joinedAt == nil { $0.joinedAt = $0.connectedAt }
            }
        }
        // The push said nothing of a call coming back (an older gateway, or a
        // push that lost the field) but the offer does: relabel the ring.
        // Read again: the offer may just have made it a hold-return ring.
        if offer.returning != nil, offer.moveId == nil, offer.holdReturnId == nil,
           let call = registry[call.uuid], ReturningCallLabel.needsRelabel(call) {
            registry.modify(uuid: call.uuid) { $0.isReturning = true }
            let name = CallerVerificationSetting.callKitName(
                ReturningCallLabel.callKitName(name: IncomingCaller(call.remoteUri, name: call.remoteName).title),
                uri: call.remoteUri, verification: call.callerVerification,
                enabled: CallerVerificationSetting.isEnabled()
            )
            let update = Self.callUpdate(remoteUri: call.callbackURI ?? "", remoteName: call.namedForCallKit(name))
            onIncomingReport?(update)
            provider.reportCall(with: call.uuid, updated: update)
        }
    }

    /// End a call whose originate marker did not check out, or that could not
    /// be placed: no call is dialed, no history row is written, and the person
    /// is told. The leg is rejected at the gateway.
    private func refuseOriginate(_ call: ActiveCall) {
        AppLog.shared.log("call", "Refused a call the PBX asked this phone to place")
        var refused = call
        // Marked so that finishing it leaves no history row, even when only
        // the offer (not the push) carried a marker.
        refused.originateRefused = true
        provider.reportCall(with: call.uuid, endedAt: Date(), reason: .failed)
        hangUpInEngine(refused)
        originateFailedNotice = OriginateFailedNotice()
        finishCall(refused, outcome: .failed)
    }

    /// What to do with a pushed call whose offer could not be fetched.
    enum OfferFailure: Equatable {
        case fail
        case awaitEnded
    }

    /// The core's `ENDED_BEFORE_OFFER`, in the `CallFailed` message when no
    /// gateway instance had the offer because the call had already ended.
    static let endedBeforeOfferMarker = "the call ended before its offer was fetched"

    /// How long a ring the core said ended before its offer was fetched is
    /// left for its `Ended` event before it is ended as missed anyway.
    var endedBeforeOfferBackstop: TimeInterval = 3

    /// `.awaitEnded` when the call ended before its offer was fetched: the
    /// core has already sent `Ended` with the reason (answered elsewhere, the
    /// caller gave up). Anything else fails the ring as before.
    static func offerFailure(for error: Error) -> OfferFailure {
        if case .CallFailed(let message) = error as? MobileError, message.contains(endedBeforeOfferMarker) {
            return .awaitEnded
        }
        return .fail
    }

    /// The offer fetch for a pushed call failed. A call that ended before it
    /// was fetched is ended by the core's `Ended` (queued to the main queue
    /// before this runs), so it is filed for what happened, never missed for
    /// a call answered elsewhere; if no `Ended` comes, the backstop ends it.
    func offerFetchFailed(uuid: UUID, error: Error) {
        switch Self.offerFailure(for: error) {
        case .fail:
            failIncomingCall(uuid: uuid)
        case .awaitEnded:
            DispatchQueue.main.asyncAfter(deadline: .now() + endedBeforeOfferBackstop) { [weak self] in
                self?.failIncomingCall(uuid: uuid)
            }
        }
    }

    /// The offer for a pushed call could not be fetched: end it in CallKit.
    /// Only a call that is still ringing — answering does not need the offer,
    /// so a late failure must not end a call the user has picked up.
    func failIncomingCall(uuid: UUID) {
        guard let call = registry[uuid], call.state == .incoming else { return }
        provider.reportCall(with: uuid, endedAt: Date(), reason: .failed)
        finishCall(call, outcome: .missed)
    }

    /// Satisfy PushKit for a push that cannot become a call (malformed, or
    /// from a gateway we do not trust): report a call and end it at once.
    ///
    /// Uses the shared provider. Ending the call through a throwaway
    /// `CXProvider` never reached the call the shared one had reported, so it
    /// was left ringing.
    func reportAndEndInvalidPush(completion: @escaping () -> Void) {
        let uuid = UUID()
        reportIncomingCall(uuid: uuid, callerUri: "Unknown", callerName: nil) { [weak self] error in
            if error == nil {
                self?.provider.reportCall(with: uuid, endedAt: Date(), reason: .failed)
            }
            completion()
        }
    }

    /// The engine's `onIncomingCall`.
    ///
    /// It only fires from `handlePushNotification`, i.e. for a call PushKit
    /// has already announced and this class has already reported, so it
    /// never reports a call itself. On iOS every incoming call must arrive by
    /// PushKit anyway. An offer for any other token — one that has since been
    /// declined or missed, arriving late — is stale and dropped; reporting it
    /// would ring a call that no longer exists.
    func handleIncomingCall(offer: CallOffer) {
        guard registry.call(callToken: offer.callToken) != nil else {
            AppLog.shared.log("app", "Ignoring an offer for a call that is not ringing")
            return
        }
        offerReceived(offer)
    }

    // MARK: - Outgoing Call

    /// Whether another call can be placed now: fewer than two calls, and none
    /// still ringing or connecting.
    var canAddCall: Bool { registry.canAddCall }

    /// What `startOutgoingCall` did.
    enum OutgoingCallStart: Equatable {
        /// Handed to CallKit to be placed over VoIP.
        case placed
        /// An emergency number: handed to the phone's own dialer (`tel:`),
        /// never placed over VoIP.
        case emergencyHandoff
        /// Not placed: no room for another call, or nothing to dial.
        case refused
    }

    /// Place a call. While another call is up it becomes the second call:
    /// the call in progress is put on hold first, through CallKit, so the
    /// system call UI shows it held.
    ///
    /// Every way of dialing comes through here (dial pad, history, contacts,
    /// links, CallKit Recents), so this is where emergency numbers are
    /// diverted to the native dialer.
    @discardableResult
    func startOutgoingCall(
        uri: String, video: Bool = false, lineID: String? = PhoneLines.shared.snapshot.outboundID
    ) -> OutgoingCallStart {
        let uri = uri.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !uri.isEmpty else { return .refused }
        if EmergencyDialer.isEmergency(uri) {
            EmergencyDialer.handOff(uri)
            return .emergencyHandoff
        }
        #if DEBUG
        if FixtureMode.isActive { return fixtureStartCall(uri: uri, lineID: lineID) }
        #endif
        guard registry.canAddCall else { return .refused }

        // Set before the request so the start action finds it. The engine's
        // id is chosen now, before dialing, so the call can be hung up by it
        // at any point — even before makeCallWithId has run.
        var call = ActiveCall(
            uuid: UUID(),
            callToken: nil,
            remoteUri: uri,
            remoteName: nil,
            direction: .outbound,
            state: .connecting
        )
        let engineID = newOutgoingCallId()
        guard PhoneLines.shared.bind(engineID, to: lineID) else { return .refused }
        call.engineCallId = engineID
        call.assignLine(lineID, accounts: PhoneLines.shared.snapshot)
        call.videoRequested = video && CallVideo.enabled && registry.calls.isEmpty && CallVideo.mayDial(uri)
        place(call, handle: uri)
        return .placed
    }

    /// "Move here": pull `pbxCall` from another of the user's devices
    /// (`pull_call`, a call to `*11` the PBX answers at once). It is shown
    /// here, in CallKit and in history as the pulled call's party, never as
    /// `*11`. `completion` is told how it ended, once, on the main queue; a
    /// refused pull leaves no history row and no failed call.
    func startPull(of pbxCall: UserCall, completion: @escaping (PullAttempt) -> Void) {
        guard registry.canAddCall else {
            completion(.failed)
            return
        }
        var call = Self.pullCall(for: pbxCall, uuid: UUID(), engineCallId: newOutgoingCallId())
        call.assignLine(nil, accounts: PhoneLines.shared.snapshot)
        pullCompletions[call.uuid] = completion
        place(call, handle: call.remoteUri)
    }

    /// The call a pull of `pbxCall` shows: its party's number (else its
    /// name) and name, counted from when it began on the other device.
    static func pullCall(for pbxCall: UserCall, uuid: UUID, engineCallId: String) -> ActiveCall {
        let number = pbxCall.remote.number.flatMap { $0.isEmpty ? nil : $0 }
        let name = pbxCall.remote.name.flatMap { $0.isEmpty ? nil : $0 }
        var call = ActiveCall(
            uuid: uuid,
            callToken: nil,
            remoteUri: number ?? pbxCall.remoteDisplay,
            remoteName: name,
            direction: .outbound,
            state: .connecting
        )
        call.engineCallId = engineCallId
        call.pullCallId = pbxCall.id
        call.originalStartedAt = pbxCall.startedAt
        call.movedFromLabel = pbxCall.deviceLabel
        return call
    }

    /// Tell a pull's "Move here" how it ended; once.
    private func settlePull(_ uuid: UUID, _ result: PullAttempt) {
        pullCompletions.removeValue(forKey: uuid)?(result)
    }

    /// Ask CallKit to start `call`, holding the call in progress first.
    private func place(_ call: ActiveCall, handle value: String) {
        let uuid = call.uuid
        var actions: [CXAction] = []
        if let talking = registry.talking {
            actions.append(CXSetHeldCallAction(call: talking.uuid, onHold: true))
        }
        registry.add(call)

        let handle = CXHandle(type: .generic, value: value)
        let startCallAction = CXStartCallAction(call: uuid, handle: handle)
        startCallAction.isVideo = call.videoRequested
        actions.append(startCallAction)

        callController.request(CXTransaction(actions: actions)) { error in
            guard let error = error else { return }
            AppLog.shared.log("app", "Failed to start call: \(error)")
            DispatchQueue.main.async {
                // CallKit refused the call outright (e.g. during a cellular
                // call); it was never placed, so it is not history.
                self.registry.remove(uuid: uuid)
                PhoneLines.shared.finish([call.engineCallId])
                self.settlePull(uuid, .failed)
            }
        }
    }

    // MARK: - Call Actions

    /// What happens to the other call when answering a second one.
    enum AnswerMode {
        /// Hold the call in progress, as CallKit's "Hold & Accept".
        case holdOthers
        /// Hang up the call in progress, as CallKit's "End & Accept".
        case endOthers
    }

    /// Answer the ringing call `uuid` from the in-app UI. Goes through
    /// CallKit so the system call UI and audio session follow; the other call
    /// is held or ended in the same transaction, ahead of the answer, as
    /// CallKit's own buttons do.
    ///
    /// Every in-app action names the call it was shown for, not whichever
    /// call is on screen by the time it runs: a second call can take the
    /// screen between the two.
    func answerCall(uuid: UUID, _ mode: AnswerMode = .holdOthers, video: Bool = false) {
        #if DEBUG
        if FixtureMode.isActive { fixtureAnswer(uuid: uuid, mode); return }
        #endif
        guard let call = registry[uuid], call.state == .incoming else { return }
        var actions: [CXAction] = []
        for other in registry.calls where other.uuid != call.uuid {
            switch mode {
            case .holdOthers:
                if other.isConnected && !other.isOnHold {
                    actions.append(CXSetHeldCallAction(call: other.uuid, onHold: true))
                }
            case .endOthers:
                actions.append(CXEndCallAction(call: other.uuid))
            }
        }
        // Consent belongs to this answer action. A later system,
        // headset or watch answer never inherits a failed video tap.
        let answer = CXAnswerCallAction(call: call.uuid)
        let acceptVideo = video && CallVideo.enabled && registry.calls.count == 1 && call.offersVideo
        registry.modify(uuid: uuid) { $0.videoAnswerAction = acceptVideo ? answer.uuid : nil }
        actions.append(answer)
        callController.request(CXTransaction(actions: actions)) { error in
            if let error = error {
                AppLog.shared.log("app", "Failed to answer call: \(error)")
            }
        }
    }

    /// End the call `uuid`. Another call stays as it was: a held call stays
    /// held until the user resumes it.
    func endCall(uuid: UUID) {
        #if DEBUG
        if FixtureMode.isActive { registry.remove(uuid: uuid); return }
        #endif
        let endAction = CXEndCallAction(call: uuid)
        let transaction = CXTransaction(action: endAction)
        callController.request(transaction) { error in
            if let error = error {
                AppLog.shared.log("app", "Failed to end call: \(error)")
            }
        }
    }

    /// Blind-transfer the connected call `uuid` to `target`.
    ///
    /// The engine blocks for up to about 45 s, so this runs off the main
    /// queue and reports back there: `nil` once the PBX has taken the call
    /// (the engine's `.ended` then ends it here and records it as
    /// transferred), or an error to show, with the call still up.
    func transferCall(uuid: UUID, to target: String, completion: @escaping (TransferError?) -> Void) {
        let target = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let call = registry[uuid], let callId = call.callId else {
            completion(.notActive)
            return
        }
        guard TransferError.isAcceptableTarget(target) else {
            completion(.invalidTarget)
            return
        }

        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try SipEngineManager.shared.transferCall(callId: callId, target: target)
                // The call's Ended(Transferred) ends and records it.
                DispatchQueue.main.async { completion(nil) }
            } catch {
                AppLog.shared.log("app", "Transfer failed: \(error)")
                DispatchQueue.main.async { completion(TransferError(error)) }
            }
        }
    }

    /// The two calls an attended transfer would join, if there are such:
    /// see `CallRegistry.attendedTransferPair`.
    var attendedTransferPair: (transferred: ActiveCall, consult: ActiveCall)? {
        registry.attendedTransferPair
    }

    /// Attended transfer: connect the far end of the `transferred` call to
    /// the far end of the `consult` call, whichever way each went, and drop
    /// out of both.
    ///
    /// Blocks for up to about 45 s off the main queue, then reports there:
    /// `nil` on success (each call's Ended(Transferred) then ends it here and
    /// records it as transferred), or an error to show, with both calls up.
    /// `transferred` and `consult` are the calls the user was shown; if they
    /// are no longer the pair (one ended, another connected) nothing is sent.
    func completeAttendedTransfer(
        transferred: UUID,
        consult: UUID,
        completion: @escaping (TransferError?) -> Void
    ) {
        guard let pair = registry.attendedTransferPair,
              pair.transferred.uuid == transferred, pair.consult.uuid == consult,
              let callId = pair.transferred.callId,
              let consultCallId = pair.consult.callId else {
            completion(.notActive)
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try SipEngineManager.shared.transferAttended(callId: callId, consultCallId: consultCallId)
                DispatchQueue.main.async { completion(nil) }
            } catch {
                AppLog.shared.log("app", "Attended transfer failed: \(error)")
                DispatchQueue.main.async { completion(TransferError(error)) }
            }
        }
    }

    /// Hold the talking call `active` and resume the held call `held`.
    ///
    /// Done in the engine with `swapCalls`; the hold changes it reports are
    /// then passed on to CallKit (see `syncHoldWithCallKit`). Nothing happens
    /// unless the two are still talking and held.
    func swapCalls(active: UUID, held: UUID) {
        #if DEBUG
        if FixtureMode.isActive { fixtureSwap(active: active, held: held); return }
        #endif
        guard registry.canSwap(active: active, held: held),
              let talking = registry[active], let activeId = talking.callId,
              let held = registry[held], let heldId = held.callId else { return }
        do {
            try SipEngineManager.shared.swapCalls(activeCallId: activeId, heldCallId: heldId)
            registry.modify(uuid: talking.uuid) { $0.setHeld(true) }
            registry.modify(uuid: held.uuid) { $0.setHeld(false) }
            scheduleHoldSync()
        } catch {
            AppLog.shared.log("app", "Failed to swap calls: \(error)")
        }
    }

    func setMuted(uuid: UUID, _ muted: Bool) {
        #if DEBUG
        if FixtureMode.isActive { registry.modify(uuid: uuid) { $0.isMuted = muted }; return }
        #endif
        guard registry[uuid] != nil else { return }
        let muteAction = CXSetMutedCallAction(call: uuid, muted: muted)
        let transaction = CXTransaction(action: muteAction)
        callController.request(transaction) { _ in }
    }

    /// Hold or resume the call `uuid`. Resuming it holds the other call.
    func setHeld(uuid: UUID, _ held: Bool) {
        #if DEBUG
        if FixtureMode.isActive { fixtureHold(uuid: uuid, held); return }
        #endif
        guard registry[uuid] != nil else { return }
        let holdAction = CXSetHeldCallAction(call: uuid, onHold: held)
        let transaction = CXTransaction(action: holdAction)
        callController.request(transaction) { error in
            if let error = error {
                AppLog.shared.log("app", "Failed to change hold: \(error)")
            }
        }
    }

    func sendDTMF(uuid: UUID, _ digits: String) {
        #if DEBUG
        if FixtureMode.isActive { _ = digits; return }
        #endif
        guard registry[uuid] != nil else { return }
        let dtmfAction = CXPlayDTMFCallAction(
            call: uuid,
            digits: digits,
            type: .singleTone
        )
        let transaction = CXTransaction(action: dtmfAction)
        callController.request(transaction) { _ in }
    }

    // MARK: - Conference

    /// Whether `mergeCalls` would do anything: see `CallRegistry.mergePair`.
    var canMergeCalls: Bool { registry.mergePair != nil }

    /// Whether a conference is up that `splitConference` would end.
    var isInConference: Bool { registry.conference.count == 2 }

    /// Merge the two connected calls into a local three-way conference.
    ///
    /// Goes through CallKit (`CXSetGroupCallAction`) so the system call UI
    /// shows one grouped call; `perform` then asks the core to mix them. The
    /// core takes both off hold and reports each `Connected` with
    /// `inConference` true. Nothing happens unless there are exactly two
    /// connected calls, neither already conferenced.
    func mergeCalls() {
        #if DEBUG
        if FixtureMode.isActive { fixtureMerge(); return }
        #endif
        guard let pair = registry.mergePair else { return }
        let action = CXSetGroupCallAction(call: pair.newer.uuid, callUUIDToGroupWith: pair.older.uuid)
        callController.request(CXTransaction(action: action)) { error in
            if let error = error {
                AppLog.shared.log("app", "Failed to merge calls: \(error)")
            }
        }
    }

    /// End the conference, keeping both calls: the newer call stays
    /// connected and the older one goes on hold, as the core reports.
    func splitConference() {
        #if DEBUG
        if FixtureMode.isActive { fixtureSplit(); return }
        #endif
        guard let newer = registry.conference.last else { return }
        let action = CXSetGroupCallAction(call: newer.uuid, callUUIDToGroupWith: nil)
        callController.request(CXTransaction(action: action)) { error in
            if let error = error {
                AppLog.shared.log("app", "Failed to split the conference: \(error)")
            }
        }
    }

    // MARK: - Recording

    /// Start recording the connected call `uuid` to a new WAV file under
    /// Application Support/Recordings.
    ///
    /// Throws `RecordingError.disclosureRequired` until the user has accepted
    /// the recording disclosure (`RecordingsStore.acceptDisclosure()`): the
    /// UI shows it, then calls this again. The call's `isRecording` follows
    /// the core's events; recording stops by itself when the call ends.
    func startRecording(uuid: UUID) throws {
        guard RecordingsStore.shared.disclosureAccepted else {
            throw RecordingError.disclosureRequired
        }
        guard let call = registry[uuid], call.isConnected, let callId = call.callId else {
            throw RecordingError.notConnected
        }
        guard !call.isRecording else { return }
        #if DEBUG
        if FixtureMode.isActive { registry.modify(uuid: uuid) { $0.isRecording = true }; return }
        #endif
        let recording = try RecordingsStore.shared.begin(
            callId: callId, remoteUri: call.remoteUri, remoteName: call.remoteName
        )
        do {
            try SipEngineManager.shared.startRecording(
                callId: callId, path: recording.url.path, tone: RecordingTone.current()
            )
        } catch {
            RecordingsStore.shared.discard(recording)
            throw RecordingError.failed(error.localizedDescription)
        }
        registry.modify(uuid: uuid) { $0.isRecording = true }
    }

    /// Stop recording the call `uuid` and keep the file.
    func stopRecording(uuid: UUID) {
        #if DEBUG
        if FixtureMode.isActive { registry.modify(uuid: uuid) { $0.isRecording = false }; return }
        #endif
        guard let call = registry[uuid], let callId = call.callId else { return }
        do {
            let path = try SipEngineManager.shared.stopRecording(callId: callId)
            RecordingsStore.shared.finish(callId: callId, path: path)
        } catch {
            AppLog.shared.log("app", "Failed to stop recording: \(error)")
        }
        registry.modify(uuid: uuid) { $0.isRecording = false }
    }

    // MARK: - Hold sync

    /// Tell CallKit about hold changes the core made by itself: holding the
    /// other calls when one connects or is resumed. CallKit has no update
    /// field for hold, so it is told the way it learns any hold: a
    /// `CXSetHeldCallAction`, which `perform` then finds already done.
    ///
    /// Coalesced onto the next main-queue turn, so the hold of one call and
    /// the resume of another go to CallKit as one transaction, hold first.
    private func scheduleHoldSync() {
        guard !holdSyncScheduled else { return }
        holdSyncScheduled = true
        DispatchQueue.main.async {
            self.holdSyncScheduled = false
            self.syncHoldWithCallKit()
        }
    }

    private func syncHoldWithCallKit() {
        let changes = CallRegistry.holdChanges(calls: registry.calls, callKitHeld: callKitHeld)
        guard !changes.isEmpty else { return }
        let actions = changes.map { CXSetHeldCallAction(call: $0.uuid, onHold: $0.onHold) }
        callController.request(CXTransaction(actions: actions)) { error in
            if let error = error {
                AppLog.shared.log("app", "Failed to report hold to CallKit: \(error)")
            }
        }
    }

    // MARK: - Lifecycle

    /// The engine has a media session up for the call: mark it connected.
    ///
    /// Both directions come through here, so transcription capture starts for
    /// inbound calls as well as outbound ones.
    ///
    /// Reached from the `Connected` event or from makeCallWithId / accept
    /// returning, in whichever order they arrive; the second is a no-op.
    private func callDidConnect(uuid: UUID, callId: String) {
        guard let call = registry[uuid], call.connectedAt == nil else { return }
        let now = Date()
        registry.modify(uuid: uuid) {
            $0.callId = callId
            $0.state = $0.isOnHold ? .onHold : .connected
            $0.connectedAt = now
            $0.isRinging = false
            $0.hasEarlyMedia = false
            if $0.holdReturnId != nil { $0.joinedAt = now }
        }

        if call.direction == .outbound {
            provider.reportOutgoingCall(with: uuid, connectedAt: now)
        }
        if call.videoRequested {
            let update = CXCallUpdate()
            update.hasVideo = SipEngineManager.shared.videoSession(callId: callId) != nil
            provider.reportCall(with: uuid, updated: update)
        }
        // A no-op unless transcription is on and a speech model is present.
        CallTranscription.shared.onCallStarted(callId: callId)
    }

    /// Tear down local state for a call that has ended, however it ended.
    /// CallKit must already have been told (by an action or `reportCall`).
    /// Any other call is left as it was; a held call stays held.
    /// Posted on the main queue after a call has ended and been recorded.
    static let callEndedNotification = Notification.Name("AriaCallEnded")

    /// Whether a call that ends gets a history row. The leg that rings this
    /// phone for a call the PBX asked it to place is not a call of its own:
    /// the outgoing call it leads to is the row. A "Move here" pull that
    /// never connected is not a call either: the call stayed where it was,
    /// as it did for a move whose audio never connected here.
    static func recordsHistory(_ call: ActiveCall) -> Bool {
        call.originate == nil && !call.originateRefused && !call.isUnconnectedPull && !call.stayedOnOtherDevice
    }

    private func finishCall(_ call: ActiveCall, outcome rawOutcome: CallOutcome) {
        PhoneLines.shared.finish([
            call.engineCallId, call.callId, call.callToken, call.callToken.map { "incoming-\($0)" }
        ])
        let outcome = rawOutcome
        AppLog.shared.log("call", "\(call.direction == .inbound ? "In" : "Out") \(call.remoteUri) ended: \(outcome.rawValue)")
        var named = call
        if let uri = call.callbackURI {
            named.remoteName = CallerNames.shared.resolve(uri: uri, current: call.remoteName, lineID: call.lineID)
        }
        // A call coming back rings in 30 s rounds until answered: one missed
        // row and one notice stand for all of a far party's rounds.
        let repeatRound = Self.foldsIntoEarlierMiss(call, outcome: outcome)
            && !ReturningCallLabel.missedNotices.claim(remoteUri: call.remoteUri)
        // Taken up here (however that call later ended: hung up, moved on,
        // transferred) or elsewhere: the next time it comes back unanswered
        // is a new miss.
        if call.isReturning, call.isConnected || outcome == .answeredElsewhere {
            ReturningCallLabel.missedNotices.release(remoteUri: call.remoteUri)
        }
        if Self.recordsHistory(call), !repeatRound {
            CallHistoryStore.shared.add(CallRecord(call: named, outcome: outcome))
        }
        defer { NotificationCenter.default.post(name: Self.callEndedNotification, object: nil) }
        // The core stops a recording when its call ends; close its entry.
        if let callId = call.callId {
            RecordingsStore.shared.finish(callId: callId, path: nil)
        }
        if Self.notifiesMissedCall(call, outcome: outcome), !repeatRound {
            LocalNotifications.postMissedCall(remoteUri: call.remoteUri, remoteName: named.remoteName,
                                              lineLabel: call.lineLabel)
        }
        if let holdReturnId = call.holdReturnId, call.connectedAt == nil {
            onUnansweredHoldReturn(holdReturnId)
        }

        // Runs on its own queue and only if the user opted in, so a slow
        // transcription cannot hold up tearing the call down.
        if let callId = call.callId {
            CallTranscription.shared.onCallEnded(callId: callId)
        }
        if call.direction == .inbound, let token = call.callToken {
            finishedTokens.insert(token)
        }
        registry.remove(uuid: call.uuid)
        callKitHeld.remove(call.uuid)

        // Normally CallKit's deactivation already did this; stopping here too
        // means a call never inherits the last one's engine or buffers. Only
        // once the last call is gone: the other call is still using it.
        if registry.isEmpty {
            SipEngineManager.shared.audioBridge.stop()
        }
    }

    /// Whether a call that ended with `outcome` gets a local "Missed call"
    /// notification. Not a hold-return ring: the PBX rings up to three rounds
    /// and sends its own Hold for me alert when nobody answered.
    static func notifiesMissedCall(_ call: ActiveCall, outcome: CallOutcome) -> Bool {
        outcome == .missed && call.holdReturnId == nil && Self.recordsHistory(call)
    }

    /// Whether a missed call is a round of a call coming back
    /// (`X-Aria-Returning`), which is filed and notified once per far party
    /// in `ReturningCallLabel.missedNotices`' window, not once per round.
    static func foldsIntoEarlierMiss(_ call: ActiveCall, outcome: CallOutcome) -> Bool {
        outcome == .missed && call.isReturning && call.holdReturnId == nil && recordsHistory(call)
    }

    /// Whether a ring turned away busy beside `calls` was missed because the
    /// user is on another call: any call up (held or not), being placed, or
    /// a Move here pull, i.e. anything past ringing in and not ended.
    static func isOnAnotherCall(_ calls: [ActiveCall]) -> Bool {
        calls.contains { $0.state != .incoming && $0.state != .ended }
    }

    /// Record an incoming call that never became one of ours.
    private func recordMissedCall(remoteUri: String, remoteName: String?, notify: Bool,
                                  onAnotherCall: Bool, lineID: String?) {
        if notify {
            LocalNotifications.postMissedCall(remoteUri: remoteUri, remoteName: remoteName,
                                              onAnotherCall: onAnotherCall,
                                              lineLabel: PhoneLines.shared.snapshot.incomingLabel(for: lineID))
        }
        var record = CallRecord.missedCall(remoteUri: remoteUri, remoteName: remoteName, onAnotherCall: onAnotherCall)
        record.lineID = lineID
        CallHistoryStore.shared.add(record)
    }

    // MARK: - State Updates

    /// Call-state events from the engine, routed to the call by its engine id.
    ///
    /// Connects are also handled where `makeCall` / `acceptCall` return. From
    /// this path come hold/mute changes (including the core holding one call
    /// when another connects or is resumed), and the end of a call the user
    /// did not end here: a remote hangup, a caller cancelling before answer,
    /// a failed outgoing call, or a completed transfer. A local hangup's
    /// `.ended` arrives after the call is already gone and matches nothing.
    func updateCallState(info: CallInfo) {
        guard let call = registry.call(engineCallId: info.callId) else { return }
        // The originate leg ends with the PBX's BYE after its REFER, and
        // "connects" with no media: neither means anything here. It is
        // finished by `finishOriginate`, from the gateway's refer.
        if call.originate != nil { return }

        switch info.state {
        case .ended:
            var ending = CallEnding.resolve(for: call, reason: info.endReason, cancelReason: info.cancelReason)
            // The PBX ended this leg after moving the call to another
            // device: "Moved to <device>", recorded as moved on. An older
            // gateway reports a remote hangup, inferred from a move this
            // phone started.
            let wasConnected = call.isConnected
            let endReason = info.endReason
            if call.lineID == nil, MainActor.assumeIsolated({
                CallMoveModel.shared.callEnded(reason: endReason, wasConnected: wasConnected)
            }) {
                ending = CallEnding(callKitReason: ending.callKitReason, outcome: .transferred)
            }
            // The PBX gave up on moving the call here: no audio arrived from
            // this phone, so the call stayed on the device it came from.
            var ended = call
            if call.lineID == nil, endReason == .noMedia {
                ended.stayedOnOtherDevice = true
                let from = call.movedFromLabel
                MainActor.assumeIsolated { CallMoveModel.shared.showStayed(on: from) }
            }
            if let reason = ending.callKitReason {
                provider.reportCall(with: call.uuid, endedAt: Date(), reason: reason)
            }
            if CallEnding.isDropped(call, reason: info.endReason) {
                droppedCallNotice = DroppedCallNotice(remote: call.displayName)
                AppLog.shared.log("call", "Dropped: connection lost")
            }
            if ending.outcome == .heldForYou {
                heldForYouNotice = HeldForYouNotice(remote: call.displayName)
                AppLog.shared.log("call", "Released into a Hold for me wait")
            }
            finishCall(ended, outcome: ending.outcome)
            return
        case .dialing, .ringing, .earlyMedia:
            if call.direction == .outbound, !call.isConnected {
                registry.modify(uuid: call.uuid) {
                    $0.isRinging = info.state == .ringing
                    $0.hasEarlyMedia = info.state == .earlyMedia
                }
            }
        case .connected, .onHold:
            if call.connectedAt == nil {
                // Events are the source of truth; the method's return may
                // arrive before or after this.
                callDidConnect(uuid: call.uuid, callId: info.callId)
            }
        default:
            break
        }

        registry.modify(uuid: call.uuid) {
            $0.isMuted = info.muted
            $0.inConference = info.inConference
            $0.isRecording = info.recording
            if let codec = info.codec { $0.codec = codec }
            if let encrypted = CallEncryption.reported(state: info.state, encrypted: info.encrypted) {
                $0.isEncrypted = encrypted
            }
            if $0.isConnected {
                $0.setHeld(info.onHold || info.state == .onHold)
            }
        }
        if EncryptionPolicy.violates(required: EncryptionPolicy.isRequired(), state: info.state, encrypted: info.encrypted),
           let current = registry[call.uuid] {
            refuseForEncryption(current, ringing: false)
            return
        }
        scheduleHoldSync()
    }

    /// The core's `on_media_recovering`: the call's audio stopped arriving
    /// (after a network change, or 3 s of silence) or came back. The call
    /// screen shows "Reconnecting…" meanwhile; the core plays the beep and
    /// the chirp.
    func mediaRecovering(callId: String, recovering: Bool) {
        registry.setRecovering(engineCallId: callId, recovering)
    }

    /// End a call because Require Encryption is on and its media is (or
    /// would be) plain. Fails closed: the call is ended in CallKit and the
    /// engine, recorded as failed, and the person is told why.
    private func refuseForEncryption(_ call: ActiveCall, ringing: Bool) {
        AppLog.shared.log("call", "Ended: Require Encryption is on and the media was not encrypted")
        provider.reportCall(with: call.uuid, endedAt: Date(), reason: .failed)
        hangUpInEngine(call)
        encryptionRefusedNotice = EncryptionRefusedNotice()
        finishCall(call, outcome: ringing ? .rejected : .failed)
    }
}

// MARK: - CXProviderDelegate

extension CallManager: CXProviderDelegate {
    func providerDidReset(_ provider: CXProvider) {
        // CallKit has dropped every call. Release ours in the engine too.
        // Every pull hears it failed now, placed or not; a later throw from
        // the engine finds nothing left to tell.
        for uuid in Array(pullCompletions.keys) { settlePull(uuid, .failed) }
        for call in registry.calls {
            finishCall(call, outcome: CallOutcome.resolve(for: call, endedLocally: true))
            hangUpInEngine(call)
        }
        callKitHeld.removeAll()
    }

    func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
        // Never over VoIP, however the start arrived (Siri, a CallKit
        // Recents entry, a path that skipped startOutgoingCall). A pull is
        // not a call placed to its party: an emergency call moves too.
        if registry[action.callUUID]?.pullCallId == nil, EmergencyDialer.isEmergency(action.handle.value) {
            action.fail()
            registry.remove(uuid: action.callUUID)
            EmergencyDialer.handOff(action.handle.value)
            return
        }
        guard let call = registry[action.callUUID] else {
            action.fail()
            settlePull(action.callUUID, .failed)
            return
        }

        guard let credentials = PhoneLines.shared.credentials(call.lineID) else {
            PhoneLines.shared.finish([call.engineCallId])
            AppLog.shared.log("app", "Cannot place call: no account configured")
            action.fail()
            registry.remove(uuid: call.uuid)
            settlePull(call.uuid, .failed)
            return
        }

        configureAudioSessionForFirstCall(except: call.uuid)

        provider.reportOutgoingCall(with: action.callUUID, startedConnectingAt: Date())
        // A started call has CallKit's default capabilities until told
        // otherwise; without holding, it could not be held for a second call.
        provider.reportCall(
            with: action.callUUID,
            updated: Self.callUpdate(remoteUri: action.handle.value, remoteName: call.namedForCallKit(call.remoteName),
                                     incoming: false)
        )
        // Fulfil now: the engine's makeCall blocks until the far end answers,
        // which can outlast the action's timeout. A failure from here on is
        // reported to CallKit as a failed call instead.
        action.fulfill()

        let uuid = call.uuid
        let uri = action.handle.value
        guard let callId = call.engineCallId else {
            provider.reportCall(with: uuid, endedAt: Date(), reason: .failed)
            finishCall(call, outcome: .failed)
            settlePull(uuid, .failed)
            return
        }
        let pullCallId = call.pullCallId

        // Make the call via Rust engine on a background thread
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try SipEngineManager.shared.ensureReady(for: callId)
                // Ended while the engine was being readied, when there may
                // have been no engine to take the hangup: never dial. From
                // here the engine exists, so a hangup by id cancels the call
                // whether it lands before or during makeCallWithId.
                let stillWanted = DispatchQueue.main.sync { self.registry[uuid] != nil }
                guard stillWanted else {
                    throw MobileError.Cancelled(message: "ended before dialling")
                }
                // A pull dials `*11` for the PBX's call; the call keeps
                // the pulled party it was given.
                let info = try pullCallId.map {
                    try SipEngineManager.shared.pullCall(callId: callId, pullCallId: $0, credentials: credentials)
                } ?? SipEngineManager.shared.makeCall(
                    callId: callId,
                    uri: uri,
                    credentials: credentials,
                    video: call.videoRequested
                )
                DispatchQueue.main.async {
                    guard self.registry[uuid] != nil else {
                        // Hung up while it was connecting: drop the leg the
                        // gateway has just set up.
                        DispatchQueue.global(qos: .utility).async {
                            try? SipEngineManager.shared.hangup(callId: info.callId)
                        }
                        self.settlePull(uuid, .cancelled)
                        return
                    }
                    self.callDidConnect(uuid: uuid, callId: info.callId)
                    self.settlePull(uuid, .connected)
                }
            } catch {
                let cancelled = Self.isCancellation(error)
                if !cancelled {
                    AppLog.shared.log("app", "Failed to \(pullCallId == nil ? "make outgoing call" : "pull call"): \(error)")
                }
                DispatchQueue.main.async {
                    // The core may have ended the call already (`Ended`,
                    // `Failed` for a refused pull); "Move here" still hears why.
                    defer { self.settlePull(uuid, PullAttempt.from(error)) }
                    guard let call = self.registry[uuid] else { return }
                    if cancelled {
                        // Hung up while ringing. The end action normally got
                        // here first; if not, the user still ended it, so it
                        // is not a failure and not a remote end.
                        self.finishCall(call, outcome: .cancelled)
                    } else {
                        // A refused pull is not a failed call: the call
                        // stays where it was.
                        self.provider.reportCall(with: uuid, endedAt: Date(), reason: call.isPull ? .remoteEnded : .failed)
                        self.finishCall(call, outcome: .failed)
                    }
                }
            }
        }
    }

    /// The user tapped to answer the ring for a call they asked this phone to
    /// place: accept with an inactive answer (no media), wait for the
    /// gateway's `originate_refer` for up to `OriginatePoller.deadline`, and
    /// only then place the outgoing call. Runs off the main queue.
    private func answerOriginate(uuid: UUID, callToken: String, target: OriginateTarget) {
        DispatchQueue.global(qos: .userInitiated).async {
            let clock = { ProcessInfo.processInfo.systemUptime }
            let started = clock()
            var outcome = OriginateOutcome.failed
            do {
                try SipEngineManager.shared.ensureReady(for: callToken)
                // The offer may still be on its way: wait for it to repeat the
                // marker, within the same deadline. A mismatch ends the call.
                while true {
                    let state = DispatchQueue.main.sync { self.registry[uuid].map(\.originateVerified) }
                    if state == true { break }
                    guard state != nil, clock() - started < OriginatePoller.deadline else {
                        DispatchQueue.main.async { self.finishOriginate(uuid: uuid, outcome: .failed) }
                        return
                    }
                    Thread.sleep(forTimeInterval: 0.1)
                }
                let info = try SipEngineManager.shared.acceptCall(callToken: callToken)
                DispatchQueue.main.async { self.registry.modify(uuid: uuid) { $0.callId = info.callId } }
                outcome = OriginatePoller.run(
                    expected: target,
                    fetch: {
                        // Ended here meanwhile: stop asking.
                        if DispatchQueue.main.sync(execute: { self.registry[uuid] == nil }) {
                            throw MobileError.CallFailed(message: "ended here")
                        }
                        return try SipEngineManager.shared.fetchOriginateRefer(callToken: callToken)
                    },
                    now: clock,
                    sleep: { Thread.sleep(forTimeInterval: $0) }
                )
            } catch {
                AppLog.shared.log("app", "Could not accept the originate call: \(error)")
            }
            DispatchQueue.main.async { self.finishOriginate(uuid: uuid, outcome: outcome) }
        }
    }

    /// The end of the originate leg: it is taken down (no history row), and
    /// when the gateway reported the refer, the outgoing call to the number
    /// is placed, once per id and never for an emergency number.
    private func finishOriginate(uuid: UUID, outcome: OriginateOutcome) {
        guard let call = registry[uuid] else { return }
        if case .dial = outcome {
            provider.reportCall(with: uuid, endedAt: Date(), reason: .remoteEnded)
        } else {
            provider.reportCall(with: uuid, endedAt: Date(), reason: .failed)
        }
        finishCall(call, outcome: .answered)
        hangUpInEngine(call)
        guard case .dial(let target) = outcome, OriginateGuard.mayDial(target) else {
            originateFailedNotice = OriginateFailedNotice()
            return
        }
        if startOutgoingCall(uri: target.to, lineID: call.lineID) == .refused {
            originateFailedNotice = OriginateFailedNotice()
        }
    }

    func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        // Answer with the call token from the push, not the fetched offer: the
        // user can answer before the offer arrives, and accepting only needs
        // the token.
        guard let call = registry[action.callUUID],
              let callToken = call.callToken else {
            action.fail()
            return
        }

        if let target = call.originate {
            registry.modify(uuid: call.uuid) { $0.state = .connecting }
            action.fulfill()
            answerOriginate(uuid: call.uuid, callToken: callToken, target: target)
            return
        }

        configureAudioSessionForFirstCall(except: call.uuid)
        let uuid = call.uuid
        let video = call.acceptsVideo(action: action.uuid, enabled: CallVideo.enabled) && registry.calls.count == 1
        registry.modify(uuid: uuid) {
            $0.state = .connecting
            $0.videoAnswerAction = nil
            $0.videoRequested = video
        }

        // Fulfil now. The accept below waits on the network (and possibly a
        // token renewal), and holding the action that long risks CallKit
        // timing it out with the caller still ringing; fulfilling also lets
        // CallKit activate the audio session while the media comes up. A
        // failure from here on is reported as a failed call.
        action.fulfill()

        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try SipEngineManager.shared.ensureReady(for: callToken)
                let info = try SipEngineManager.shared.acceptCall(callToken: callToken, video: video)
                DispatchQueue.main.async {
                    guard self.registry[uuid] != nil else {
                        // Hung up while the accept was in flight.
                        DispatchQueue.global(qos: .utility).async {
                            try? SipEngineManager.shared.hangup(callId: info.callId)
                        }
                        return
                    }
                    self.callDidConnect(uuid: uuid, callId: info.callId)
                }
            } catch {
                AppLog.shared.log("app", "Failed to accept call: \(error)")
                // With an unknown outcome (Timeout, NetworkError) the core
                // reports Ended and cleans the call up itself. A refused
                // accept leaves it offered at the gateway, ringing the caller
                // with nobody here, so reject it.
                if !Self.acceptOutcomeUnknown(error) {
                    DispatchQueue.global(qos: .utility).async {
                        try? SipEngineManager.shared.rejectCall(callToken: callToken)
                    }
                }
                DispatchQueue.main.async {
                    guard let call = self.registry[uuid] else { return }
                    self.provider.reportCall(with: uuid, endedAt: Date(), reason: .failed)
                    self.finishCall(call, outcome: .failed)
                }
            }
        }
    }

    /// CallKit gave up waiting for an action. Answer and start are fulfilled
    /// at once, so this should not happen for them, but if it does the call
    /// is dead in CallKit and must not be left up in the engine.
    func provider(_ provider: CXProvider, timedOutPerforming action: CXAction) {
        guard let callAction = action as? CXCallAction,
              callAction is CXAnswerCallAction || callAction is CXStartCallAction,
              let call = registry[callAction.callUUID] else { return }
        AppLog.shared.log("app", "CallKit timed out performing \(type(of: action))")
        provider.reportCall(with: call.uuid, endedAt: Date(), reason: .failed)
        finishCall(call, outcome: call.connectedAt != nil ? .answered : .failed)
        hangUpInEngine(call)
    }

    /// Ends one call. With "End & Accept" CallKit sends this for the call in
    /// progress just ahead of the answer, so ending it must leave the other
    /// call (and the audio engine) alone.
    func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        guard let call = registry[action.callUUID] else {
            action.fulfill()
            return
        }

        finishCall(call, outcome: CallOutcome.resolve(for: call, endedLocally: true))
        action.fulfill()
        hangUpInEngine(call)
    }

    /// Release a call the user ended here.
    ///
    /// A connected call, or an outgoing call at any stage, is hung up by its
    /// id: the core cancels a ringing call at the gateway (or never dials
    /// one not yet sent) and `makeCallWithId` throws `Cancelled`. An
    /// incoming call that was never answered is rejected instead. Runs off
    /// the main queue, since it waits on the network.
    private func hangUpInEngine(_ call: ActiveCall) {
        switch call.releaseOnLocalEnd {
        case .hangup(let callId):
            DispatchQueue.global(qos: .userInitiated).async {
                try? SipEngineManager.shared.hangup(callId: callId)
            }
        case .reject(let callToken):
            DispatchQueue.global(qos: .userInitiated).async {
                try? SipEngineManager.shared.ensureReady(for: callToken)
                try? SipEngineManager.shared.rejectCall(callToken: callToken)
            }
        case .none:
            break
        }
    }

    func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        if let callId = registry[action.callUUID]?.callId {
            try? SipEngineManager.shared.setMute(callId: callId, muted: action.isMuted)
        }
        registry.modify(uuid: action.callUUID) { $0.isMuted = action.isMuted }
        action.fulfill()
    }

    /// Hold or resume one call, whether CallKit asks (its Hold, Swap or "Hold
    /// & Accept") or the app does. Resuming a call while another is talking
    /// is a swap in the engine. A request that only reports a hold the core
    /// already made changes nothing in the engine.
    func provider(_ provider: CXProvider, perform action: CXSetHeldCallAction) {
        let uuid = action.callUUID
        let request = CallRegistry.holdRequest(for: uuid, onHold: action.isOnHold, in: registry)
        do {
            switch request {
            case .none:
                break
            case .notConnected:
                action.fail()
                return
            case .hold(let callId):
                try SipEngineManager.shared.setHold(callId: callId, onHold: true)
                registry.modify(uuid: uuid) { $0.setHeld(true) }
            case .resume(let callId):
                try SipEngineManager.shared.setHold(callId: callId, onHold: false)
                registry.modify(uuid: uuid) { $0.setHeld(false) }
            case .swap(let activeCallId, let heldCallId):
                try SipEngineManager.shared.swapCalls(activeCallId: activeCallId, heldCallId: heldCallId)
                if let talking = registry.call(engineCallId: activeCallId) {
                    registry.modify(uuid: talking.uuid) { $0.setHeld(true) }
                }
                registry.modify(uuid: uuid) { $0.setHeld(false) }
            }
        } catch {
            AppLog.shared.log("app", "Failed to change hold: \(error)")
            action.fail()
            return
        }
        if action.isOnHold {
            callKitHeld.insert(uuid)
        } else {
            callKitHeld.remove(uuid)
        }
        action.fulfill()
        // A swap held the other call too; CallKit has to hear about that.
        scheduleHoldSync()
    }

    /// Merge (grouped with another call) or split (ungrouped), whether
    /// CallKit's own Merge button asked or the app did.
    func provider(_ provider: CXProvider, perform action: CXSetGroupCallAction) {
        let request = CallRegistry.groupRequest(
            for: action.callUUID, groupWith: action.callUUIDToGroupWith, in: registry
        )
        do {
            switch request {
            case .refuse:
                action.fail()
                return
            case .none:
                break
            case .merge(let callA, let callB):
                try SipEngineManager.shared.conferenceMerge(callA: callA, callB: callB)
                for id in [callA, callB] {
                    guard let call = registry.call(engineCallId: id) else { continue }
                    registry.modify(uuid: call.uuid) {
                        $0.inConference = true
                        $0.setHeld(false)
                    }
                    // Mixed calls are off hold; CallKit treats the group as
                    // one active call.
                    callKitHeld.remove(call.uuid)
                }
            case .split:
                // The core's events say which call went on hold.
                guard let id = registry[action.callUUID]?.callId else { action.fail(); return }
                try SipEngineManager.shared.conferenceSplit(callId: id)
            }
        } catch {
            AppLog.shared.log("app", "Failed to change the conference: \(error)")
            action.fail()
            return
        }
        action.fulfill()
        scheduleHoldSync()
    }

    func provider(_ provider: CXProvider, perform action: CXPlayDTMFCallAction) {
        if let callId = registry[action.callUUID]?.callId {
            try? SipEngineManager.shared.sendDtmf(callId: callId, digit: action.digits)
        }
        action.fulfill()
    }

    /// CallKit activates the session once for the first call and keeps it
    /// active while any call is up (it may deactivate it while every call is
    /// held, and activate it again on resume). The bridge follows the
    /// session; starting it again while it runs is a no-op.
    func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        // CallKit has activated the session: the hardware is ours until it
        // deactivates it. Only now may the audio engine start.
        SipEngineManager.shared.audioBridge.start()
        refreshAudioRoute()
    }

    func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        SipEngineManager.shared.audioBridge.stop()
    }

    // MARK: - Audio Session

    /// Configure the session for a call, unless another call already has it
    /// running: changing the sample rate under a live session would make the
    /// audio engine rebuild mid-call.
    private func configureAudioSessionForFirstCall(except uuid: UUID) {
        guard !registry.calls.contains(where: { $0.uuid != uuid && $0.isConnected }) else { return }
        configureAudioSession()
    }

    /// Set the category for a call. CallKit activates the session itself
    /// (then calls `didActivate`); activating it here as well raced CallKit
    /// and could leave the session at normal priority. Output starts on the
    /// receiver — the speaker is the user's choice, not a default.
    private func configureAudioSession() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .voiceChat, options: [
                .allowBluetoothHFP,
            ])
            try session.setPreferredSampleRate(48000)
            try session.setPreferredIOBufferDuration(0.02) // 20ms
        } catch {
            AppLog.shared.log("app", "Failed to configure audio session: \(error)")
        }
    }
}

// MARK: - Call Model

struct ActiveCall: Identifiable {
    let id = UUID()
    let uuid: UUID
    /// When the call was placed or started ringing.
    let startedAt = Date()
    var callToken: String? {
        didSet { deriveEngineCallId() }
    }
    /// The engine's id for the call once it has connected.
    var callId: String? {
        didSet { if let callId = callId { engineCallId = callId } }
    }
    /// The id the engine's events carry for this call, known before it
    /// connects: `incoming-<call_token>` for an incoming call, and for an
    /// outgoing one the id from its first `.dialing` event.
    var engineCallId: String?
    /// Captured once, before the CallKit transaction or the incoming report.
    var lineID: String?
    var lineLabel: String?

    mutating func assignLine(_ id: String?, accounts: CallingAccounts) {
        lineID = id
        lineLabel = direction == .inbound ? accounts.incomingLabel(for: id) : accounts.outgoingLabel(for: id)
    }

    /// A callback keeps its SIP destination for signaling. Render the same
    /// readable name or number as the original ring in the system and app UI.
    var displayParty: IncomingCaller? {
        direction == .inbound || remoteUri.contains("@") ? IncomingCaller(remoteUri, name: remoteName) : nil
    }

    var callbackURI: String? {
        direction == .inbound ? IncomingCaller(remoteUri, name: remoteName).callbackURI : remoteUri
    }

    func namedForCallKit(_ name: String?) -> String? {
        if direction == .inbound {
            return IncomingCaller.notificationTitle(IncomingCaller(callbackURI ?? "", name: name).title, line: lineLabel)
        }
        let title = remoteUri.contains("@") ? IncomingCaller(remoteUri, name: name).title : name
        guard let lineLabel else { return title }
        return "\(title ?? remoteUri) · \(lineLabel)"
    }

    var remoteUri: String
    var remoteName: String?
    var direction: CallDirection
    var state: ActiveCallState
    var isMuted: Bool = false
    var isOnHold: Bool = false
    /// Mixed with the other call in a local three-way conference.
    var inConference: Bool = false
    /// Being recorded to a WAV file.
    var isRecording: Bool = false
    /// Whether the call's media is encrypted (SRTP to the PBX), from its
    /// call-state events (`CallInfo.encrypted`); nil until the core has
    /// reported it on `Connected`. See `CallEncryption`.
    var isEncrypted: Bool?
    /// The negotiated codec by its SDP name (`PCMU`, `PCMA`, `opus`,
    /// `G729`), once there is media.
    var codec: String?
    var connectedAt: Date?
    /// When the call began on the device it was moved from; nil for a call
    /// that did not move here.
    var originalStartedAt: Date?
    /// The offer fetched for an incoming call, once it has arrived.
    var offer: CallOffer?
    /// Volatile consent for this call only. Never stored in call history.
    var videoAnswerAction: UUID?
    var videoRequested = false
    /// The Hold for me wait whose far party is back, and who they are: from
    /// the push, confirmed by the offer.
    var holdReturnId: String?
    var holdReturnName: String?
    /// The PBX is ringing the user's own call back to them after a failed
    /// move (`X-Aria-Returning`): from the push, or the offer when the push
    /// did not say. The caller is the far party.
    var isReturning = false
    /// When a hold-return call was answered here: Still on hold is offered
    /// for `HoldReturnRules.stillOnHoldWindow` after it.
    var joinedAt: Date?
    /// The request, when this call is the leg that rings this phone for a call
    /// the user asked it to place (`X-Aria-Originate`): from the push. Never
    /// answered for the user, never in history, never carries media.
    var originate: OriginateTarget?
    /// The offer repeated the push's marker exactly.
    var originateVerified = false
    /// An offer's marker that did not match the push (or came with none): the
    /// call is ended and, like the leg itself, leaves no history row.
    var originateRefused = false
    /// The PBX's verdict on the caller ID, from the push.
    var callerVerification: CallerVerification?
    /// The PBX's id of the call this one pulls from another of the user's
    /// devices ("Move here"); nil for any other call.
    var pullCallId: String?
    /// The call's audio stopped arriving and the core is recovering it
    /// (`on_media_recovering`): "Reconnecting…".
    var isRecovering = false
    /// The device a moved or pulled call came from, when known: named when
    /// the call stays there because its audio never connected here.
    var movedFromLabel: String?
    /// The PBX ended this moved or pulled call here because no audio
    /// arrived from this phone (`EndReason.noMedia`): the call went on on
    /// the device it came from, so it is not a call of this phone's.
    var stayedOnOtherDevice = false

    /// Outgoing 180/183 status. Only one of these can be true at a time.
    var isRinging = false
    var hasEarlyMedia = false

    /// A "Move here" pull.
    var isPull: Bool { pullCallId != nil }

    /// A pull that has not connected: refused, or still being placed.
    var isUnconnectedPull: Bool { isPull && connectedAt == nil }

    /// What a call that is still being set up says: "Moving call here…"
    /// for a pull, else "Calling…" or "Connecting…".
    var connectingStatus: String {
        if isPull { return String(localized: "Moving call here…") }
        if direction == .outbound && isRinging { return String(localized: "Ringing…") }
        if hasEarlyMedia { return String(localized: "Connecting…") }
        return direction == .outbound ? String(localized: "Calling…") : String(localized: "Connecting…")
    }

    init(
        uuid: UUID,
        callToken: String?,
        remoteUri: String,
        remoteName: String?,
        direction: CallDirection,
        state: ActiveCallState
    ) {
        self.uuid = uuid
        self.callToken = callToken
        self.remoteUri = remoteUri
        self.remoteName = remoteName
        self.direction = direction
        self.state = state
        deriveEngineCallId()
    }

    private mutating func deriveEngineCallId() {
        if engineCallId == nil, direction == .inbound, let token = callToken {
            engineCallId = "incoming-\(token)"
        }
    }

    /// What the engine must do when the user ends this call here.
    enum EngineRelease: Equatable {
        case hangup(callId: String)
        case reject(callToken: String)
        case none
    }

    var releaseOnLocalEnd: EngineRelease {
        if let callId = callId { return .hangup(callId: callId) }
        switch direction {
        case .outbound:
            // Chosen before dialing, so valid before, during and after it:
            // the core cancels a ringing call at the gateway by this id.
            return engineCallId.map { .hangup(callId: $0) } ?? .none
        case .inbound:
            return callToken.map { .reject(callToken: $0) } ?? .none
        }
    }

    /// The name a hold-return ring shows: who is back.
    var holdReturnLabelName: String {
        HoldReturnLabel.name(holdReturnName: holdReturnName, callerName: remoteName, callerUri: remoteUri)
    }

    /// Whether the call has connected (and not yet ended), held or not.
    var isConnected: Bool { connectedAt != nil }

    /// Record a hold change on a connected call.
    mutating func setHeld(_ held: Bool) {
        isOnHold = held
        // The core stops recovering a call it holds.
        if held { isRecovering = false }
        if isConnected { state = held ? .onHold : .connected }
    }

    var duration: TimeInterval {
        guard let began = originalStartedAt ?? connectedAt else { return 0 }
        return Date().timeIntervalSince(began)
    }

    var displayName: String {
        displayParty?.formattedTitle ?? remoteName ?? remoteUri
    }

    enum CallDirection {
        case inbound, outbound
    }

    enum ActiveCallState {
        case incoming, connecting, connected, onHold, ended
    }
}

// MARK: - Call Outcome

/// How a call ended, from the user's side. Recorded in call history.
enum CallOutcome: String, Codable {
    /// Connected, then ended by either side.
    case answered
    /// Connected, then handed to another party by transfer (blind or
    /// attended).
    case transferred
    /// Incoming, picked up on another of the user's devices.
    case answeredElsewhere
    /// Incoming, never answered here: the caller gave up or it could not be
    /// delivered.
    case missed
    /// Incoming, declined by the user.
    case rejected
    /// Outgoing, abandoned by the user before it connected.
    case cancelled
    /// Could not be set up.
    case failed
    /// The PBX released this phone into a Hold for me wait; the far party is
    /// still on the line. Not a failure and not a missed call.
    case heldForYou

    static func resolve(for call: ActiveCall, endedLocally: Bool) -> CallOutcome {
        if call.connectedAt != nil { return .answered }
        switch call.direction {
        case .inbound: return endedLocally ? .rejected : .missed
        case .outbound: return endedLocally ? .cancelled : .failed
        }
    }
}

/// How to report a call the engine ended, to CallKit and to history.
///
/// The core says why in `CallInfo.endReason`. Endings that follow the app's
/// own action (a local hangup, a cancel, our own decline) were already
/// reported to CallKit and recorded by that action, and their `Ended` arrives
/// after the call is gone here; if one does reach a live call it is finished
/// without a second CallKit report.
struct CallEnding: Equatable {
    /// nil: CallKit already knows, from the action that caused it.
    let callKitReason: CXCallEndedReason?
    let outcome: CallOutcome

    static func resolve(for call: ActiveCall, reason: EndReason?, cancelReason: CancelReason? = nil) -> CallEnding {
        let connected = call.connectedAt != nil
        // The PBX canceled the ring because another device or person
        // answered (`Reason: SIP;cause=200`): never a missed call.
        if cancelReason == .answeredElsewhere, !connected, call.direction == .inbound {
            return CallEnding(callKitReason: .answeredElsewhere, outcome: .answeredElsewhere)
        }
        switch reason {
        case .remoteHangup:
            return CallEnding(callKitReason: .remoteEnded, outcome: connected ? .answered : unconnectedRemoteEnd(call))
        case .callerCancelled:
            return CallEnding(callKitReason: .unanswered, outcome: .missed)
        case .answeredElsewhere:
            return CallEnding(callKitReason: .answeredElsewhere, outcome: .answeredElsewhere)
        case .rejected:
            // Our own decline is recorded by the end action and its Ended
            // never matches a live call, so this one was declined elsewhere.
            return CallEnding(callKitReason: .declinedElsewhere, outcome: .rejected)
        case .transferred:
            return CallEnding(callKitReason: .remoteEnded, outcome: .transferred)
        case .heldForYou:
            return CallEnding(callKitReason: .remoteEnded, outcome: .heldForYou)
        case .moved:
            // Moved on to another of the user's devices: recorded as moved
            // on, as a transfer is, never as a failure.
            return CallEnding(callKitReason: .remoteEnded, outcome: .transferred)
        case .noMedia:
            // A move or pull whose audio never connected here: the call
            // stayed on the other device. Not a failure there or here.
            return CallEnding(callKitReason: .remoteEnded, outcome: .failed)
        case .failed:
            // A refused pull: the call stayed on the other device.
            if call.isUnconnectedPull { return CallEnding(callKitReason: .remoteEnded, outcome: .failed) }
            return CallEnding(callKitReason: .failed, outcome: connected ? .answered : .failed)
        case .localHangup, .cancelled:
            return CallEnding(callKitReason: nil, outcome: CallOutcome.resolve(for: call, endedLocally: true))
        case nil:
            // A core without end reasons: infer from the call's state.
            if connected { return CallEnding(callKitReason: .remoteEnded, outcome: .answered) }
            switch call.direction {
            case .inbound: return CallEnding(callKitReason: .unanswered, outcome: .missed)
            case .outbound: return CallEnding(callKitReason: .failed, outcome: .failed)
            }
        }
    }

    /// A connected call the core ended with `Failed`: its gateway instance
    /// went away and the call could not be kept (after 15 s when another
    /// instance answers, 60 s otherwise). The core reports it exactly once.
    static func isDropped(_ call: ActiveCall, reason: EndReason?) -> Bool {
        reason == .failed && call.connectedAt != nil
    }

    private static func unconnectedRemoteEnd(_ call: ActiveCall) -> CallOutcome {
        call.direction == .inbound ? .missed : .failed
    }
}

/// Why a transfer did not happen. In every case the call is still up.
enum TransferError: LocalizedError, Equatable {
    case invalidTarget
    case notActive
    /// The PBX refused the REFER, or reported that the transfer failed. The
    /// core's message says which, with the SIP status when there is one.
    case refused(String)
    case timedOut
    case unavailable
    /// A transfer the gateway or PBX cannot make (an older PBX joins only a
    /// call this phone answered to one it placed).
    case unsupported

    init(_ error: Error) {
        switch error as? MobileError {
        case .InvalidTarget: self = .invalidTarget
        case .InvalidState: self = .notActive
        case .TransferUnsupported: self = .unsupported
        case .CallFailed(let message): self = .refused(message)
        case .Timeout: self = .timedOut
        default: self = .unavailable
        }
    }

    var errorDescription: String? {
        switch self {
        case .invalidTarget:
            return "That number can't be transferred to. Check it and try again."
        case .notActive:
            return "This call can't be transferred right now."
        case .refused(let message):
            return Self.describeRefusal(message)
        case .timedOut:
            return "The phone system didn't respond in time. The call has not been transferred."
        case .unavailable:
            return "Couldn't reach the phone system. The call has not been transferred."
        case .unsupported:
            return "The phone system can't join these calls. Both calls are still up."
        }
    }

    /// The core's `CallFailed` message, as a sentence for the user, with the
    /// common SIP statuses spelled out.
    static func describeRefusal(_ message: String) -> String {
        let detail = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !detail.isEmpty else {
            return "The phone system refused the transfer. You're still on the call."
        }
        var sentence = detail.prefix(1).uppercased() + detail.dropFirst()
        if !sentence.hasSuffix(".") { sentence += "." }
        if let reason = sipCode(in: detail).flatMap(sipReason) {
            sentence += " \(reason)"
        }
        return sentence
    }

    private static func sipCode(in message: String) -> Int? {
        guard let range = message.range(of: #"SIP (\d{3})"#, options: .regularExpression) else { return nil }
        return Int(message[range].dropFirst(4))
    }

    private static func sipReason(_ code: Int) -> String? {
        switch code {
        case 404, 484: return "That number doesn't exist."
        case 408, 480: return "Nobody answered there."
        case 486, 600: return "That line is busy."
        case 603: return "The call was declined there."
        default: return nil
        }
    }

    /// What the core would reject locally: empty, or characters that do not
    /// belong in a SIP URI header.
    static func isAcceptableTarget(_ target: String) -> Bool {
        let forbidden = CharacterSet(charactersIn: "\r\n<>")
        return !target.isEmpty && target.rangeOfCharacter(from: forbidden) == nil
    }
}

/// A bounded record of recent call tokens, oldest dropped first.
struct RecentTokens {
    let capacity: Int
    private var order: [String] = []
    private var members: Set<String> = []

    init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    func contains(_ token: String) -> Bool {
        members.contains(token)
    }

    mutating func insert(_ token: String) {
        guard members.insert(token).inserted else { return }
        order.append(token)
        if order.count > capacity {
            members.remove(order.removeFirst())
        }
    }
}

/// What to do with a VoIP push, given the calls already known.
enum IncomingPushTriage: Equatable {
    /// A new call, with room for it: no call, or one connected call (call
    /// waiting).
    case accept
    /// A call already ringing or in progress, or one that has ended.
    case duplicate
    /// A different call while two are in progress, or while one is still
    /// ringing or being set up. Answering a waiting call next to one that
    /// has not connected cannot hold that one, and when it connects the core
    /// would hold the call the user is talking on.
    case busy

    static func decide(callToken: String, calls: [ActiveCall], finishedTokens: RecentTokens) -> IncomingPushTriage {
        if calls.contains(where: { $0.callToken == callToken }) || finishedTokens.contains(callToken) {
            return .duplicate
        }
        return CallRegistry.hasRoom(for: calls) ? .accept : .busy
    }
}

// MARK: - Call Registry

/// The calls this phone has, oldest first, and the rules that pick which one
/// the call screen shows and what hold and transfer can do with them.
struct CallRegistry {
    /// The core refuses a third live call.
    static let maximumCalls = 2

    private(set) var calls: [ActiveCall] = []

    var isEmpty: Bool { calls.isEmpty }
    var count: Int { calls.count }

    subscript(uuid: UUID) -> ActiveCall? {
        calls.first { $0.uuid == uuid }
    }

    /// The call an engine event belongs to.
    func call(engineCallId: String) -> ActiveCall? {
        calls.first { $0.engineCallId == engineCallId }
    }

    func call(callToken: String) -> ActiveCall? {
        calls.first { $0.callToken == callToken }
    }

    mutating func add(_ call: ActiveCall) {
        guard self[call.uuid] == nil else { return }
        calls.append(call)
    }

    /// Change the call `uuid`, if it is still here.
    /// `on_media_recovering` for the call with that engine id.
    mutating func setRecovering(engineCallId: String, _ recovering: Bool) {
        guard let call = call(engineCallId: engineCallId), call.isRecovering != recovering else { return }
        modify(uuid: call.uuid) { $0.isRecovering = recovering }
    }

    mutating func modify(uuid: UUID, _ change: (inout ActiveCall) -> Void) {
        guard let index = calls.firstIndex(where: { $0.uuid == uuid }) else { return }
        change(&calls[index])
    }

    @discardableResult
    mutating func remove(uuid: UUID) -> ActiveCall? {
        guard let index = calls.firstIndex(where: { $0.uuid == uuid }) else { return nil }
        return calls.remove(at: index)
    }

    /// The connected call that is off hold, if any.
    var talking: ActiveCall? {
        calls.first { $0.isConnected && !$0.isOnHold }
    }

    /// The call the call screen shows: one that needs answering, then one
    /// being set up, then the call being talked on, then the newest (a held
    /// call left on its own, which the screen offers to resume).
    var foreground: ActiveCall? {
        calls.last { $0.state == .incoming }
            ?? calls.last { $0.state == .connecting }
            ?? talking
            ?? calls.last
    }

    /// Every call but the foreground one, oldest first.
    var background: [ActiveCall] {
        let foregroundId = foreground?.uuid
        return calls.filter { $0.uuid != foregroundId }
    }

    /// Whether `swapCalls` can hold `active` and resume `held`: the first is
    /// the talking call and the second a different connected call on hold.
    /// With both held there is nothing to swap; the screen offers Resume.
    func canSwap(active: UUID, held: UUID) -> Bool {
        // The core refuses a swap while the calls are mixed.
        guard !calls.contains(where: { $0.inConference }) else { return false }
        guard let talking = talking, talking.uuid == active,
              let other = self[held], other.uuid != active else { return false }
        return other.isConnected && other.isOnHold
    }

    /// Room for another call, and none still ringing or being set up.
    var canAddCall: Bool { Self.hasRoom(for: calls) }

    static func hasRoom(for calls: [ActiveCall]) -> Bool {
        calls.count < maximumCalls
            && !calls.contains { $0.state == .incoming || $0.state == .connecting }
    }

    /// The calls an attended transfer would join: nil unless there are
    /// exactly two connected calls, each either answered or placed by this
    /// phone. The consultation call (`consult`) is the one being talked on,
    /// or the newer one when both are held; the other is `transferred`.
    var attendedTransferPair: (transferred: ActiveCall, consult: ActiveCall)? {
        let connected = calls.filter { $0.isConnected && $0.callId != nil }
        guard connected.count == 2, connected[0].lineID == connected[1].lineID else { return nil }
        let older = connected[0], newer = connected[1]
        if !older.isOnHold, newer.isOnHold {
            return (newer, older)
        }
        return (older, newer)
    }

    // MARK: Conference

    /// The calls in the conference, oldest first: empty, or both calls.
    var conference: [ActiveCall] {
        calls.filter { $0.inConference }
    }

    /// The two calls a merge would mix: exactly two connected calls with
    /// engine ids, held or not, neither already conferenced. The core
    /// refuses anything else.
    var mergePair: (older: ActiveCall, newer: ActiveCall)? {
        guard calls.count == 2 else { return nil }
        let connected = calls.filter { $0.isConnected && $0.callId != nil && !$0.inConference }
        guard connected.count == 2, connected[0].lineID == connected[1].lineID else { return nil }
        return (connected[0], connected[1])
    }

    /// What the engine must do for a `CXSetGroupCallAction`.
    enum GroupRequest: Equatable {
        /// Already so: grouping two conferenced calls, or ungrouping a call
        /// that is not in one.
        case none
        /// Unknown calls, or calls the core cannot mix.
        case refuse
        /// `conference_merge(callA, callB)`, the older call first.
        case merge(callA: String, callB: String)
        case split
    }

    static func groupRequest(for uuid: UUID, groupWith other: UUID?, in registry: CallRegistry) -> GroupRequest {
        guard let call = registry[uuid] else { return .refuse }
        guard let other = other else {
            return call.inConference ? .split : .none
        }
        guard let partner = registry[other], partner.uuid != call.uuid else { return .refuse }
        if call.inConference && partner.inConference { return .none }
        guard let pair = registry.mergePair,
              Set([pair.older.uuid, pair.newer.uuid]) == Set([call.uuid, partner.uuid]),
              let callA = pair.older.callId, let callB = pair.newer.callId else {
            return .refuse
        }
        return .merge(callA: callA, callB: callB)
    }

    /// What the engine must do for a `CXSetHeldCallAction`.
    enum HoldRequest: Equatable {
        /// Nothing: the call is already in that state (the action reports a
        /// hold the core made).
        case none
        /// Refuse the action: the call is unknown or has not connected, and
        /// the core holds only connected calls. Fulfilling it would show a
        /// ringing call as held in CallKit.
        case notConnected
        case hold(callId: String)
        case resume(callId: String)
        /// Resume `heldCallId` while `activeCallId` is talking.
        case swap(activeCallId: String, heldCallId: String)
    }

    static func holdRequest(for uuid: UUID, onHold: Bool, in registry: CallRegistry) -> HoldRequest {
        guard let call = registry[uuid], call.isConnected, let callId = call.callId else {
            return .notConnected
        }
        guard call.isOnHold != onHold else { return .none }
        if onHold { return .hold(callId: callId) }
        // Resuming one conferenced call resumes both: not a swap.
        if let talking = registry.talking, talking.uuid != uuid, let talkingId = talking.callId,
           !(talking.inConference && call.inConference) {
            return .swap(activeCallId: talkingId, heldCallId: callId)
        }
        return .resume(callId: callId)
    }

    struct HoldChange: Equatable {
        let uuid: UUID
        let onHold: Bool
    }

    /// The hold changes CallKit has not been told about, given the calls it
    /// believes are held: holds first, so CallKit never sees two calls
    /// talking at once. Only connected calls are on hold in the core.
    static func holdChanges(calls: [ActiveCall], callKitHeld: Set<UUID>) -> [HoldChange] {
        let connected = calls.filter { $0.isConnected }
        let holds = connected.filter { $0.isOnHold && !callKitHeld.contains($0.uuid) }
        let resumes = connected.filter { !$0.isOnHold && callKitHeld.contains($0.uuid) }
        return holds.map { HoldChange(uuid: $0.uuid, onHold: true) }
            + resumes.map { HoldChange(uuid: $0.uuid, onHold: false) }
    }
}

/// A call the PBX released into a Hold for me wait; the far party is still on
/// the line and the PBX will ring again when a person answers.
struct HeldForYouNotice: Identifiable, Equatable {
    let id = UUID()
    let remote: String

    var message: String {
        String(localized: "Holding for you")
    }
}

/// A call that was dropped because the connection was lost.
/// "Could not place the call": the call this phone was asked to place was not.
struct OriginateFailedNotice: Identifiable, Equatable {
    let id = UUID()
    var message: String { OriginateLabel.couldNotPlace }
}

struct DroppedCallNotice: Identifiable, Equatable {
    let id = UUID()
    let remote: String

    var message: String {
        String(localized: "Call dropped — connection lost")
    }
}

/// Why a recording did not start.
enum RecordingError: LocalizedError, Equatable {
    /// The user has not accepted the recording disclosure yet.
    case disclosureRequired
    /// Only a connected call can be recorded.
    case notConnected
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .disclosureRequired:
            return "Before recording, confirm that you will tell the other party the call is being recorded."
        case .notConnected:
            return "Only a connected call can be recorded."
        case .failed(let message):
            return "Recording could not start: \(message)"
        }
    }
}

enum CallManagerError: LocalizedError {
    case busy
    case duplicate

    var errorDescription: String? {
        switch self {
        case .busy:
            return "Another call is in progress."
        case .duplicate:
            return "This call has already been reported."
        }
    }
}

// MARK: - Fixture mode

#if DEBUG
/// In fixture mode the call actions change the registry directly instead of
/// going through CallKit and the engine, so the call screen responds to taps
/// in UI tests and screenshot runs.
extension CallManager {
    /// Replace every call with `calls` (oldest first).
    func loadFixture(calls: [ActiveCall]) {
        registry = CallRegistry()
        calls.forEach { registry.add($0) }
    }

    fileprivate func fixtureStartCall(uri: String, lineID: String?) -> OutgoingCallStart {
        guard registry.canAddCall else { return .refused }
        if let talking = registry.talking {
            registry.modify(uuid: talking.uuid) { $0.setHeld(true) }
        }
        var call = ActiveCall(uuid: UUID(), callToken: nil, remoteUri: uri, remoteName: nil,
                              direction: .outbound, state: .connected)
        call.assignLine(lineID, accounts: PhoneLines.shared.snapshot)
        call.callId = "fx-\(call.uuid.uuidString.prefix(8))"
        call.connectedAt = Date()
        call.isEncrypted = true
        registry.add(call)
        return .placed
    }

    fileprivate func fixtureAnswer(uuid: UUID, _ mode: AnswerMode) {
        guard registry[uuid]?.state == .incoming else { return }
        for other in registry.calls where other.uuid != uuid {
            switch mode {
            case .holdOthers: registry.modify(uuid: other.uuid) { $0.setHeld(true) }
            case .endOthers: registry.remove(uuid: other.uuid)
            }
        }
        registry.modify(uuid: uuid) { call in
            call.callId = "fx-\(uuid.uuidString.prefix(8))"
            call.connectedAt = Date()
            call.state = .connected
            if call.holdReturnId != nil { call.joinedAt = call.connectedAt }
        }
    }

    fileprivate func fixtureSwap(active: UUID, held: UUID) {
        guard registry.canSwap(active: active, held: held) else { return }
        registry.modify(uuid: active) { $0.setHeld(true) }
        registry.modify(uuid: held) { $0.setHeld(false) }
    }

    fileprivate func fixtureMerge() {
        guard let pair = registry.mergePair else { return }
        for uuid in [pair.older.uuid, pair.newer.uuid] {
            registry.modify(uuid: uuid) { $0.inConference = true; $0.setHeld(false) }
        }
    }

    /// As the core does: the newer call stays connected, the older is held.
    fileprivate func fixtureSplit() {
        let members = registry.conference
        guard members.count == 2 else { return }
        registry.modify(uuid: members[0].uuid) { $0.inConference = false; $0.setHeld(true) }
        registry.modify(uuid: members[1].uuid) { $0.inConference = false; $0.setHeld(false) }
    }

    fileprivate func fixtureHold(uuid: UUID, _ held: Bool) {
        if !held, let talking = registry.talking, talking.uuid != uuid {
            registry.modify(uuid: talking.uuid) { $0.setHeld(true) }
        }
        registry.modify(uuid: uuid) { $0.setHeld(held) }
    }
}
#endif
