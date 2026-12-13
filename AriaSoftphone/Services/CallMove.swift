import AriaKit
import Foundation

// Moving a call between the user's own devices (PBX `/api/v1/me/calls/...`).
//
// The far party's leg stays up on the PBX; only this user's device leg is
// swapped. The app speaks REST with its extension JWT and never sends SIP
// `Replaces`.

// MARK: - Wire types

// `UserCall`, `UserDevice` and `MoveStatus` are in AriaKit; their
// user-facing names are here, against the app's string catalog.

extension UserCall {
    /// The far party as shown: name, else number, else a placeholder.
    var remoteDisplay: String {
        if let name = remote.name, !name.isEmpty { return name }
        if let number = remote.number, !number.isEmpty { return number }
        return String(localized: "Unknown caller")
    }

    var deviceLabel: String {
        if let label = device.label, !label.isEmpty { return label }
        return String(localized: "another device")
    }
}

extension UserDevice {
    var displayName: String {
        if let label, !label.isEmpty { return label }
        if let userAgent, !userAgent.isEmpty { return userAgent }
        return String(localized: "Device")
    }
}

/// What the PBX's WebSocket says about calls on the user's devices.
enum CallMoveEvent: Equatable {
    case activeElsewhere(UserCall)
    case moved(callId: String, from: String, to: String)
    case ended(callId: String)
    /// The PBX gave up on a move (`call_move_failed`); the call stays put.
    case moveFailed(callId: String, moveId: String?, detail: String?)

    /// Parse one text frame; nil for any other event.
    static func parse(_ text: String) -> CallMoveEvent? {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = object["type"] as? String else { return nil }
        switch type {
        case "call_active_elsewhere":
            guard let call = object["call"],
                  let callData = try? JSONSerialization.data(withJSONObject: call),
                  let decoded = try? PbxApiClient.jsonDecoder.decode(UserCall.self, from: callData) else { return nil }
            return .activeElsewhere(decoded)
        case "call_moved":
            guard let callId = object["call_id"] as? String,
                  let from = object["from_registration_id"] as? String,
                  let to = object["to_registration_id"] as? String else { return nil }
            return .moved(callId: callId, from: from, to: to)
        case "call_ended":
            guard let callId = object["call_id"] as? String else { return nil }
            return .ended(callId: callId)
        case "call_move_failed":
            guard let callId = object["call_id"] as? String else { return nil }
            return .moveFailed(callId: callId, moveId: object["move_id"] as? String, detail: object["detail"] as? String)
        default:
            return nil
        }
    }
}

// MARK: - Rules

enum CallMoveRules {
    /// The `+sip.instance` URN this install is known by. The gateway registers
    /// the phone with the PBX, so it is derived from the device id the PBX
    /// issued at `devices/register`.
    static func sipInstance(deviceId: String) -> String {
        let id = deviceId.lowercased()
        return UUID(uuidString: id) != nil ? "urn:uuid:\(id)" : id
    }

    /// The call to offer in the banner: a call of the user's that is not on
    /// this phone. Ours is one registered by this device, or one whose leg
    /// Call-ID is in `ownCallIds`. While a call is up here nothing is offered.
    static func elsewhereCall(
        in calls: [UserCall],
        ownRegistrationId: String?,
        ownCallIds: Set<String> = [],
        dismissed: Set<String> = [],
        hasLocalCall: Bool
    ) -> UserCall? {
        guard !hasLocalCall else { return nil }
        let others = calls.filter { call in
            if dismissed.contains(call.id) { return false }
            if let own = ownRegistrationId, call.device.registrationId == own { return false }
            if let sip = call.sipCallId, ownCallIds.contains(sip) { return false }
            return true
        }
        // A talking call before a held one, then the oldest.
        return others.sorted {
            if ($0.state == "active") != ($1.state == "active") { return $0.state == "active" }
            return $0.startedAt < $1.startedAt
        }.first
    }

    /// The call of ours on the PBX: the one this device holds the leg of.
    static func ownCall(in calls: [UserCall], ownRegistrationId: String?, ownCallIds: Set<String> = []) -> UserCall? {
        calls.first { call in
            if let own = ownRegistrationId, call.device.registrationId == own { return true }
            if let sip = call.sipCallId { return ownCallIds.contains(sip) }
            return false
        }
    }

    /// Devices a call can be moved to: online, and not this one.
    static func targets(_ devices: [UserDevice], ownRegistrationId: String?) -> [UserDevice] {
        devices.filter { $0.online && $0.registrationId != ownRegistrationId }
    }
}

// MARK: - Pending moves

/// Moves this phone started and is waiting for the PBX's INVITE of.
///
/// The INVITE carries `X-Aria-Move: <move_id>`; one this phone did not start
/// rings like any call. Thread-safe: the PushKit callback reads it
/// synchronously.
final class PendingMoveStore {
    struct Entry: Equatable {
        /// When the call started on the device it is leaving.
        let callStartedAt: Date
        let fromLabel: String
        let registeredAt: Date
    }

    static let shared = PendingMoveStore()
    /// The PBX gives up on a move after 20 s.
    static let lifetime: TimeInterval = 30

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    func register(moveId: String, callStartedAt: Date, fromLabel: String, now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        entries = entries.filter { now.timeIntervalSince($0.value.registeredAt) < Self.lifetime }
        entries[moveId] = Entry(callStartedAt: callStartedAt, fromLabel: fromLabel, registeredAt: now)
    }

    /// The move, once: a replay of the same push finds nothing.
    func consume(moveId: String, now: Date = Date()) -> Entry? {
        lock.lock(); defer { lock.unlock() }
        guard let entry = entries.removeValue(forKey: moveId),
              now.timeIntervalSince(entry.registeredAt) < Self.lifetime else { return nil }
        return entry
    }

    /// Forget a move that failed, so a late INVITE for it rings normally.
    func discard(moveId: String) {
        lock.lock(); defer { lock.unlock() }
        entries[moveId] = nil
    }

    func reset() {
        lock.lock(); defer { lock.unlock() }
        entries = [:]
    }
}

// MARK: - Pull

/// How one "Move here" pull (`pull_call`) ended.
enum PullAttempt: Equatable {
    /// The PBX answered and the call is up on this phone.
    case connected
    /// SIP 404: the PBX node the INVITE reached has no such call. In a
    /// cluster it may be on the other node, which only the move API reaches.
    case nothingToPull
    /// SIP 491: a transfer or another move of the call is under way.
    case busy
    /// The user hung up the pull before it connected.
    case cancelled
    /// Anything else.
    case failed

    /// The attempt a `pull_call` error stands for.
    static func from(_ error: Error) -> PullAttempt {
        switch error as? MobileError {
        case .NothingToPull: return .nothingToPull
        case .PullBusy: return .busy
        case .Cancelled: return .cancelled
        default: return .failed
        }
    }
}

/// What "Move here" does after a pull attempt.
enum PullStep: Equatable {
    /// The call is here.
    case done
    /// Pull again after this many seconds.
    case retry(after: TimeInterval)
    /// Ask the PBX to move the call with the API (`POST /me/calls/{id}/move`).
    case fallBackToMove
    /// Give up and say why.
    case fail(String)
    /// Give up quietly: the user hung up.
    case stop
}

enum CallPullRules {
    /// A busy call (491) is pulled once more after this long.
    static let busyRetryDelay: TimeInterval = 1

    static var busyMessage: String {
        String(localized: "The call is being moved or transferred. Try again in a moment.")
    }

    /// The next step after attempt number `attempt` (from 1) ended in `result`.
    static func next(after result: PullAttempt, attempt: Int) -> PullStep {
        switch result {
        case .connected: return .done
        case .nothingToPull: return .fallBackToMove
        case .busy: return attempt < 2 ? .retry(after: busyRetryDelay) : .fail(busyMessage)
        case .cancelled: return .stop
        case .failed: return .fail(String(localized: "The call could not be moved."))
        }
    }
}

/// Places the pull for "Move here": the call manager in the app.
protocol CallPuller {
    @MainActor func pull(_ call: UserCall) async -> PullAttempt
}

/// Pulls through `CallManager`, which shows the call as `call`'s party.
struct LiveCallPuller: CallPuller {
    @MainActor func pull(_ call: UserCall) async -> PullAttempt {
        await withCheckedContinuation { continuation in
            CallManager.shared.startPull(of: call) { continuation.resume(returning: $0) }
        }
    }
}

// MARK: - Backend

protocol CallMoveBackend {
    func activeCalls() async throws -> [UserCall]
    func devices() async throws -> [UserDevice]
    func currentDevice(sipInstance: String) async throws -> UserDevice
    /// POST /me/calls/{id}/move → the move id.
    func move(callId: String, to registrationId: String) async throws -> String
    /// GET /me/moves/{move_id}.
    func moveStatus(moveId: String) async throws -> MoveStatus
    func eventStreamRequest() async throws -> URLRequest?
}

enum CallMoveBackends {
    /// Fixtures in fixture mode, else the PBX.
    static var current: CallMoveBackend {
        #if DEBUG
        if FixtureMode.isActive { return FixtureCallMoveBackend() }
        #endif
        return LiveCallMoveBackend()
    }

    /// The pull for "Move here": none in fixture mode, where the API move's
    /// fixture stands in.
    static var puller: CallPuller? {
        #if DEBUG
        if FixtureMode.isActive { return nil }
        #endif
        return LiveCallPuller()
    }
}

struct LiveCallMoveBackend: CallMoveBackend {
    private func withClient<T>(_ operation: @escaping (PbxApiClient, String) async throws -> T) async throws -> T {
        let apiUrl = AccountSettings.load().apiUrl
        guard !apiUrl.isEmpty else { throw PbxSessionError.notSignedIn }
        let client = PbxApiClient(baseUrl: apiUrl)
        return try await PbxSession.shared.authorized { try await operation(client, $0) }
    }

    func activeCalls() async throws -> [UserCall] {
        try await withClient { try await $0.activeCalls(jwt: $1) }
    }

    func devices() async throws -> [UserDevice] {
        try await withClient { try await $0.userDevices(jwt: $1) }
    }

    func currentDevice(sipInstance: String) async throws -> UserDevice {
        try await withClient { try await $0.currentDevice(jwt: $1, sipInstance: sipInstance) }
    }

    func move(callId: String, to registrationId: String) async throws -> String {
        try await withClient { try await $0.moveCall(jwt: $1, callId: callId, toRegistrationId: registrationId) }
    }

    func moveStatus(moveId: String) async throws -> MoveStatus {
        try await withClient { try await $0.moveStatus(jwt: $1, moveId: moveId) }
    }

    func eventStreamRequest() async throws -> URLRequest? {
        let apiUrl = AccountSettings.load().apiUrl
        guard !apiUrl.isEmpty, KeychainStore.get(KeychainStore.jwtKey) != nil else { return nil }
        let client = PbxApiClient(baseUrl: apiUrl)
        let jwt = try await PbxSession.shared.authorized { $0 }
        var request = URLRequest(url: try client.eventStreamURL())
        request.setValue("Bearer \(jwt)", forHTTPHeaderField: "Authorization")
        return request
    }
}

// MARK: - Model

/// "Moved to <device>", shown when the PBX ended this phone's leg after a
/// move; "Moved to another device" when the device is not known. With
/// `stayed`, the other way round: a call moved or pulled here that the PBX
/// ended because its audio never connected here, so it stayed on
/// `deviceName`.
struct MovedNotice: Identifiable, Equatable {
    let id = UUID()
    let deviceName: String?
    let shownAt: Date
    var stayed = false

    init(deviceName: String?, shownAt: Date = Date(), stayed: Bool = false) {
        self.deviceName = deviceName
        self.shownAt = shownAt
        self.stayed = stayed
    }

    var message: String {
        let named = deviceName.flatMap { $0.isEmpty ? nil : $0 }
        if stayed {
            guard let named else { return String(localized: "The call stayed on the other device: audio didn't connect here") }
            return String(localized: "The call stayed on \(named): audio didn't connect here")
        }
        guard let named else { return String(localized: "Moved to another device") }
        return String(localized: "Moved to \(named)")
    }
}

/// The user's calls on their other devices, and moving calls between devices.
///
/// Fresh on the foreground, every 15 s while active, and on the WebSocket's
/// call events.
@MainActor
final class CallMoveModel: ObservableObject {
    static let shared = CallMoveModel(backend: CallMoveBackends.current, puller: CallMoveBackends.puller)
    static let pollInterval: TimeInterval = 15
    /// How often a pending move is asked about.
    static let movePollInterval: TimeInterval = 2
    /// A move the PBX never settles is given up on this long after its 202.
    static let moveTimeout: TimeInterval = 30

    /// The call to offer in the banner.
    @Published private(set) var elsewhere: UserCall?
    /// The other devices a call here could move to.
    @Published private(set) var devices: [UserDevice] = []
    @Published private(set) var isMoving = false
    /// The call "Move here" is bringing to this phone, while it pulls.
    @Published private(set) var pullingCallId: String?
    /// A move the PBX accepted (202) and has not yet settled.
    @Published private(set) var pendingMove: PendingMove?
    /// Whether a new move must wait: one is being asked for or is unsettled.
    var isBusy: Bool { isMoving || pendingMove != nil }
    @Published var errorMessage: String?
    @Published var notice: MovedNotice?

    /// Whether a call is up on this phone (set by the call manager's owner).
    var hasLocalCall: () -> Bool = { CallManager.shared.activeCall != nil }
    /// Leg Call-IDs known to be this phone's, when any are.
    var ownCallIds: () -> Set<String> = { [] }
    /// The device id the PBX issued at registration.
    var deviceId: () -> String = { UserDefaults.standard.string(forKey: AccountSettings.Key.pbxDeviceId) ?? "" }
    var isSignedIn: () -> Bool = { AccountSettings.load().isProvisioned }

    /// A move between the 202 and its outcome.
    struct PendingMove: Equatable {
        let moveId: String
        let callId: String
    }

    let pending: PendingMoveStore
    private let backend: CallMoveBackend
    /// "Move here" pulls first when there is one; else it asks the API.
    private let puller: CallPuller?
    private let sleeper: (TimeInterval) async throws -> Void
    private var pollTask: Task<Void, Never>?
    private var timeoutTask: Task<Void, Never>?
    private(set) var ownRegistrationId: String?
    private var calls: [UserCall] = []
    private var dismissed: Set<String> = []
    private var timer: Timer?
    private var socketTask: Task<Void, Never>?
    private var isActive = false
    /// A move away from this phone in flight: the device it goes to.
    private var leavingTo: (name: String, since: Date)?
    /// The device the PBX last said this phone's call moved to
    /// (`call_moved`), for naming it when the call ends here.
    private var movedAwayTo: (registrationId: String, since: Date)?

    init(
        backend: CallMoveBackend,
        pending: PendingMoveStore = .shared,
        puller: CallPuller? = nil,
        sleeper: @escaping (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    ) {
        self.backend = backend
        self.pending = pending
        self.puller = puller
        self.sleeper = sleeper
    }

    // MARK: Lifecycle

    func becameActive() {
        guard isSignedIn() else { return }
        isActive = true
        Task { await refresh() }
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { Task { await self?.refresh() } }
        }
        startListening()
    }

    /// Start the socket when it is not running: a push woke the app, and
    /// the events it carries (Hold for me's transcript) are wanted now.
    func ensureListening() {
        guard socketTask == nil else { return }
        becameActive()
    }

    func resignedActive() {
        isActive = false
        timer?.invalidate()
        timer = nil
        socketTask?.cancel()
        socketTask = nil
    }

    func reset() {
        resignedActive()
        calls = []
        elsewhere = nil
        devices = []
        ownRegistrationId = nil
        dismissed = []
        notice = nil
        errorMessage = nil
        clearPendingMove()
        leavingTo = nil
        movedAwayTo = nil
        pending.reset()
    }

    // MARK: Reading

    func refresh() async {
        guard isSignedIn() else { return }
        _ = await ownRegistration()
        if let fresh = try? await backend.activeCalls() {
            calls = fresh
            recompute()
        }
    }

    /// Recompute the banner; called when the local call set changes too.
    func recompute() {
        let candidate = CallMoveRules.elsewhereCall(
            in: calls,
            ownRegistrationId: ownRegistrationId,
            ownCallIds: ownCallIds(),
            dismissed: dismissed,
            hasLocalCall: hasLocalCall()
        )
        elsewhere = candidate
    }

    /// Another of the user's devices has a call, offered or not.
    var hasCallElsewhere: Bool {
        CallMoveRules.elsewhereCall(
            in: calls, ownRegistrationId: ownRegistrationId, ownCallIds: ownCallIds(), hasLocalCall: false
        ) != nil
    }

    func dismissBanner() {
        if let call = elsewhere { dismissed.insert(call.id) }
        elsewhere = nil
    }

    /// This phone's registration at the PBX, cached once found.
    func ownRegistration() async -> String? {
        if let ownRegistrationId { return ownRegistrationId }
        let id = deviceId()
        guard !id.isEmpty,
              let device = try? await backend.currentDevice(sipInstance: CallMoveRules.sipInstance(deviceId: id))
        else { return nil }
        ownRegistrationId = device.registrationId
        return device.registrationId
    }

    /// The `+sip.instance` this phone registers with, nil before it has a device id.
    func ownSipInstance() -> String? {
        let id = deviceId()
        return id.isEmpty ? nil : CallMoveRules.sipInstance(deviceId: id)
    }

    /// A call of the user's from the last read.
    func call(withId id: String) -> UserCall? { calls.first { $0.id == id } }

    /// A move this phone started through the PBX's own trigger (`left_network`
    /// answered `moved`): its INVITE is answered with no ring.
    func registerMove(moveId: String, callId: String) {
        let call = call(withId: callId)
        pending.register(moveId: moveId, callStartedAt: call?.startedAt ?? Date(), fromLabel: call?.deviceLabel ?? "")
        trackMove(moveId: moveId, callId: callId)
    }

    func loadDevices() async {
        guard let all = try? await backend.devices() else { return }
        devices = CallMoveRules.targets(all, ownRegistrationId: await ownRegistration())
    }

    // MARK: Moving

    /// Whether "Move here" is bringing `call` to this phone: pulling it, or
    /// waiting for the PBX's INVITE of a move.
    func isMovingHere(_ call: UserCall) -> Bool {
        pullingCallId == call.id || pendingMove?.callId == call.id
    }

    /// "Move here": bring `call` to this phone. It is pulled (`pull_call`,
    /// answered by the PBX at once); a busy call is pulled once more after
    /// a second; when the PBX node has no such call (the other node of a
    /// cluster may hold it) the API moves it instead, and the PBX's INVITE
    /// follows through the push gateway and is answered on arrival.
    func moveHere(_ call: UserCall) async {
        guard !isBusy else { return }
        isMoving = true
        pullingCallId = call.id
        defer {
            isMoving = false
            pullingCallId = nil
        }
        if let puller {
            switch await pull(call, with: puller) {
            case .done, .stop, .retry:
                return
            case .fail(let message):
                errorMessage = message
                return
            case .fallBackToMove:
                // Only a call the PBX still lists; one that is gone ended
                // while this phone tried.
                if let fresh = try? await backend.activeCalls() {
                    calls = fresh
                    recompute()
                    guard fresh.contains(where: { $0.id == call.id }) else {
                        errorMessage = String(localized: "That call has ended")
                        return
                    }
                }
            }
        }
        await moveWithApi(call)
    }

    /// Pull until the rules say stop: a busy call is retried once.
    private func pull(_ call: UserCall, with puller: CallPuller) async -> PullStep {
        var attempt = 1
        while true {
            let step = CallPullRules.next(after: await puller.pull(call), attempt: attempt)
            guard case .retry(let delay) = step else { return step }
            do { try await sleeper(delay) } catch { return .stop }
            attempt += 1
        }
    }

    /// `POST /me/calls/{id}/move` to this phone's registration.
    private func moveWithApi(_ call: UserCall) async {
        do {
            guard let own = await ownRegistration() else {
                errorMessage = String(localized: "This phone is not registered with your phone system yet.")
                return
            }
            let moveId = try await backend.move(callId: call.id, to: own)
            pending.register(moveId: moveId, callStartedAt: call.startedAt, fromLabel: call.deviceLabel)
            trackMove(moveId: moveId, callId: call.id)
        } catch {
            errorMessage = Self.describe(error)
        }
    }

    /// "Move to…": send the call this phone is on to `device`.
    func moveOwnCall(to device: UserDevice) async -> Bool {
        guard !isBusy else { return false }
        isMoving = true
        defer { isMoving = false }
        do {
            let fresh = try await backend.activeCalls()
            guard let mine = CallMoveRules.ownCall(
                in: fresh, ownRegistrationId: await ownRegistration(), ownCallIds: ownCallIds()
            ) else {
                errorMessage = String(localized: "The phone system does not show this call yet.")
                return false
            }
            let moveId = try await backend.move(callId: mine.id, to: device.registrationId)
            leavingTo = (device.displayName, Date())
            trackMove(moveId: moveId, callId: mine.id)
            return true
        } catch {
            errorMessage = Self.describe(error)
            return false
        }
    }

    // MARK: Pending move

    /// Watch a move the PBX accepted until it is moved, failed, the call
    /// ends, or `moveTimeout` passes. Poll errors never extend the timeout.
    private func trackMove(moveId: String, callId: String) {
        if let old = pendingMove, old.moveId != moveId { pending.discard(moveId: old.moveId) }
        clearPendingMove()
        pendingMove = PendingMove(moveId: moveId, callId: callId)
        let sleeper = self.sleeper
        timeoutTask = Task { [weak self] in
            do { try await sleeper(Self.moveTimeout) } catch { return }
            guard let self, self.pendingMove?.moveId == moveId else { return }
            // One last look: the app may have been suspended while the move
            // went through.
            if let status = try? await self.backend.moveStatus(moveId: moveId), status.status == .moved {
                self.moveSettled(moveId: moveId)
            } else {
                self.moveFailed(moveId: moveId)
            }
        }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await sleeper(Self.movePollInterval) } catch { return }
                guard let self, self.pendingMove?.moveId == moveId else { return }
                guard let status = try? await self.backend.moveStatus(moveId: moveId),
                      self.pendingMove?.moveId == moveId else { continue }
                switch status.status {
                case .moved: self.moveSettled(moveId: moveId)
                case .failed: self.moveFailed(moveId: moveId)
                case .pending, .ringing: continue
                }
            }
        }
    }

    /// Stop watching: cancel both tasks and forget the move.
    private func clearPendingMove() {
        pollTask?.cancel()
        pollTask = nil
        timeoutTask?.cancel()
        timeoutTask = nil
        pendingMove = nil
    }

    private func moveSettled(moveId: String) {
        guard pendingMove?.moveId == moveId else { return }
        clearPendingMove()
    }

    /// The move did not happen: the call stays where it was.
    private func moveFailed(moveId: String) {
        guard pendingMove?.moveId == moveId else { return }
        clearPendingMove()
        pending.discard(moveId: moveId)
        leavingTo = nil
        errorMessage = String(localized: "Couldn't move the call")
    }

    /// When the PBX ends this phone's leg right after a move away, the
    /// device it went to; consumed once.
    func takeMovedAway(now: Date = Date()) -> String? {
        defer { leavingTo = nil }
        guard let leavingTo, now.timeIntervalSince(leavingTo.since) < 60 else { return nil }
        return leavingTo.name
    }

    /// A call moved or pulled here ended because its audio never connected
    /// here (`EndReason.noMedia`): it stayed on `deviceName`. Said instead
    /// of "Call ended"; never a sound.
    func showStayed(on deviceName: String?, now: Date = Date()) {
        notice = MovedNotice(deviceName: deviceName, shownAt: now, stayed: true)
    }

    func showMoved(to deviceName: String) {
        notice = MovedNotice(deviceName: deviceName)
    }

    /// A call on this phone ended. True when it ended because it moved to
    /// another device: the PBX said so (`EndReason.moved`), or, from an
    /// older gateway, a connected call ended by the far end right after
    /// this phone moved it away. Shows "Moved to <device>" ("another
    /// device" when not known). Never plays a sound: the core has already
    /// played the handoff chirp.
    func callEnded(reason: EndReason?, wasConnected: Bool, now: Date = Date()) -> Bool {
        if reason == .moved {
            let name = takeMovedAway(now: now) ?? movedAwayDeviceName(now: now)
            // The `call_moved` event may have named the device already.
            if let notice, !notice.stayed, notice.deviceName != nil, name == nil || name == notice.deviceName,
               now.timeIntervalSince(notice.shownAt) < 10 { return true }
            notice = MovedNotice(deviceName: name, shownAt: now)
            return true
        }
        if reason == .remoteHangup, wasConnected, let name = takeMovedAway(now: now) {
            notice = MovedNotice(deviceName: name, shownAt: now)
            return true
        }
        return false
    }

    /// The device from the last `call_moved` away from this phone.
    private func movedAwayDeviceName(now: Date) -> String? {
        guard let movedAwayTo, now.timeIntervalSince(movedAwayTo.since) < 60 else { return nil }
        return devices.first { $0.registrationId == movedAwayTo.registrationId }?.displayName
    }

    nonisolated static func describe(_ error: Error) -> String {
        if case PbxApiClient.ApiError.httpError(let code, let message) = error {
            switch code {
            case 404: return String(localized: "That call has ended")
            case 409: return String(localized: "The call can't be moved right now")
            case 422: return String(localized: "That device is offline")
            default: return message.isEmpty ? String(localized: "The call could not be moved.") : message
            }
        }
        return String(localized: "The call could not be moved.")
    }

    // MARK: Events

    func handle(_ event: CallMoveEvent) {
        switch event {
        case .activeElsewhere(let call):
            calls.removeAll { $0.id == call.id }
            calls.append(call)
        case .ended(let callId):
            calls.removeAll { $0.id == callId }
            dismissed.remove(callId)
            if let move = pendingMove, move.callId == callId {
                clearPendingMove()
                pending.discard(moveId: move.moveId)
                leavingTo = nil
            }
        case .moveFailed(let callId, let moveId, _):
            if let move = pendingMove, moveId.map({ $0 == move.moveId }) ?? (move.callId == callId) {
                moveFailed(moveId: move.moveId)
            }
        case .moved(let callId, let from, let to):
            if let move = pendingMove, move.callId == callId { moveSettled(moveId: move.moveId) }
            calls.removeAll { $0.id == callId }
            if from == ownRegistrationId {
                movedAwayTo = (to, Date())
                nameMovedNotice(to: to)
            }
            Task { await refresh() }
        }
        recompute()
    }

    /// This phone's call moved to `registrationId`: say where, unless this
    /// phone sent it there (that end names it). A "Moved to another device"
    /// already up is named once the device is known.
    private func nameMovedNotice(to registrationId: String) {
        guard leavingTo == nil, notice == nil || (notice?.stayed == false && notice?.deviceName == nil) else { return }
        if let target = devices.first(where: { $0.registrationId == registrationId }) {
            showMoved(to: target.displayName)
            return
        }
        Task {
            guard let all = try? await backend.devices(),
                  let target = all.first(where: { $0.registrationId == registrationId }),
                  leavingTo == nil, notice == nil || (notice?.stayed == false && notice?.deviceName == nil) else { return }
            showMoved(to: target.displayName)
        }
    }

    private func startListening() {
        socketTask?.cancel()
        socketTask = Task { [weak self] in
            var failures = 0
            while !Task.isCancelled {
                guard let self else { return }
                let heard = await self.listenOnce()
                failures = heard ? 0 : failures + 1
                let delay = min(60.0, 2.0 * Double(1 << min(failures, 5)))
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
        }
    }

    /// One socket's life; true when it delivered a frame.
    private func listenOnce() async -> Bool {
        guard isActive, let request = try? await backend.eventStreamRequest() else { return false }
        let task = URLSession.shared.webSocketTask(with: request)
        task.resume()
        var heard = false
        while !Task.isCancelled {
            do {
                let frame = try await task.receive()
                heard = true
                if case .string(let text) = frame {
                    if let event = CallMoveEvent.parse(text) { handle(event) }
                    if let hold = HoldWaitEvent.parse(text) { HoldForMeModel.shared.handle(hold) }
                    if let proximity = ProximityEvent.parse(text) { Proximity.shared.handle(proximity) }
                }
            } catch {
                break
            }
        }
        task.cancel(with: .goingAway, reason: nil)
        return heard
    }
}

/// A call the PBX rings back to the user because a move failed and the
/// device it was on had already let go (`X-Aria-Returning`). The caller is
/// the far party, named as usual.
enum ReturningCallLabel {
    /// The status line on the app's incoming screen.
    static var status: String { String(localized: "Your call is coming back") }

    /// CallKit has one line for the caller: the far party, then why it rings.
    static func callKitName(name: String) -> String {
        String(localized: "\(name) · Your call is coming back")
    }

    /// One missed call, in history and as a notice, per far party for calls
    /// coming back in ten minutes: the PBX rings the call again every 30
    /// seconds (`Reason: SIP;cause=480` ends each round), and each unanswered
    /// round would otherwise file and post one more.
    static let missedNotices = MissedNoticeGate(window: 600)

    /// The window runs from the first missed round, so a call that keeps
    /// coming back for longer than it is filed again once per window.
    final class MissedNoticeGate {
        private let window: TimeInterval
        private var lastNotice: [String: Date] = [:]
        private let lock = NSLock()

        init(window: TimeInterval) { self.window = window }

        /// Whether to post the notice for `remoteUri` now; true at most once
        /// per `window` for the same party.
        func claim(remoteUri: String, now: Date = Date()) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            lastNotice = lastNotice.filter { now.timeIntervalSince($0.value) < window }
            guard lastNotice[remoteUri] == nil else { return false }
            lastNotice[remoteUri] = now
            return true
        }

        /// The call coming back from `remoteUri` was answered (here or
        /// elsewhere): the next time it comes back unanswered is a new miss.
        func release(remoteUri: String) {
            lock.lock()
            defer { lock.unlock() }
            lastNotice[remoteUri] = nil
        }
    }

    /// Whether an offer saying the call is coming back should relabel this
    /// call: it is still ringing, not yet marked, and no other label (Hold
    /// for me, a move, a call to place) has the line.
    static func needsRelabel(_ call: ActiveCall) -> Bool {
        call.state == .incoming && !call.isReturning && call.holdReturnId == nil
            && call.originate == nil && call.movedFromLabel == nil
    }
}

enum CallMoveLabel {
    /// How a moved call this phone did not ask for is named when it rings.
    static func unrequested(name: String, from device: String?) -> String {
        let source = device ?? String(localized: "another device")
        return String(localized: "\(name) · Moving call from \(source)")
    }
}
