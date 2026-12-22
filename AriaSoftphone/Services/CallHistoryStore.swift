import AriaKit
import Foundation

/// One finished call, as shown in History.
struct CallRecord: Codable, Identifiable, Equatable {
    enum Direction: String, Codable {
        case inbound, outbound
    }

    var id = UUID()
    let direction: Direction
    let remoteUri: String
    let remoteName: String?
    /// When the call was placed or started ringing.
    let startedAt: Date
    /// Talk time; zero for a call that never connected.
    let duration: TimeInterval
    let outcome: CallOutcome
    /// The PBX's id for the call (`/cdrs`), once matched or imported from
    /// there. Nil for a call only this phone knows about.
    var serverId: String?
    /// Nil for the primary account and records written before multi-account support.
    var lineID: String?
    /// The PBX's verdict on the caller ID, from the push or the PBX's own
    /// record of the call. Kept whatever the setting says; the setting only
    /// decides whether it is shown.
    var callerVerification: CallerVerification?
    /// Turned away as busy while the user was on another call. The PBX cannot
    /// CANCEL a device that already answered busy, so whether someone else
    /// took the call is unknown. Nil (not stored) for any other call, and for
    /// records saved before this existed.
    var missedOnAnotherCall: Bool?

    /// A PBX sync may add a privacy marker to a call already stored here.
    /// Optional for records written by earlier versions.
    var callerWithheld: Bool?

    var incomingCaller: IncomingCaller? {
        direction == .inbound ? IncomingCaller(remoteUri, name: remoteName, withheld: callerWithheld == true) : nil
    }

    /// Always call back the complete, original address, never a stripped extension.
    var callbackURI: String? { direction == .inbound ? incomingCaller?.callbackURI : remoteUri }
    var displayParty: IncomingCaller? {
        if direction == .inbound { return incomingCaller }
        return remoteUri.contains("@") ? IncomingCaller(remoteUri, name: remoteName) : nil
    }
    var visibleNumber: String? {
        if let party = displayParty { return party.number }
        return remoteUri
    }

    var displayName: String {
        if let caller = displayParty { return caller.title }
        if let name = remoteName, !name.isEmpty { return name }
        return remoteUri
    }

    /// An incoming call nobody here picked up.
    var isMissed: Bool {
        direction == .inbound && outcome == .missed
    }

    init(
        direction: Direction,
        remoteUri: String,
        remoteName: String?,
        startedAt: Date,
        duration: TimeInterval,
        outcome: CallOutcome
    ) {
        self.direction = direction
        self.remoteUri = remoteUri
        self.remoteName = remoteName
        self.startedAt = startedAt
        self.duration = max(0, duration)
        self.outcome = outcome
    }

    /// A missed incoming call, filed now; `onAnotherCall` when it was turned
    /// away as busy because the user was already on a call.
    static func missedCall(remoteUri: String, remoteName: String?, onAnotherCall: Bool,
                           at startedAt: Date = Date()) -> CallRecord {
        var record = CallRecord(direction: .inbound, remoteUri: remoteUri, remoteName: remoteName,
                                startedAt: startedAt, duration: 0, outcome: .missed)
        if onAnotherCall { record.missedOnAnotherCall = true }
        return record
    }

    /// Missed while the user was on another call: see `missedOnAnotherCall`.
    var isMissedOnAnotherCall: Bool {
        isMissed && missedOnAnotherCall == true
    }

    /// The record for a call that has just ended.
    init(call: ActiveCall, outcome: CallOutcome, endedAt: Date = Date()) {
        self.init(
            direction: call.direction == .inbound ? .inbound : .outbound,
            remoteUri: call.remoteUri,
            remoteName: call.remoteName,
            startedAt: call.startedAt,
            duration: call.connectedAt.map { endedAt.timeIntervalSince($0) } ?? 0,
            outcome: outcome
        )
        callerVerification = call.callerVerification
        lineID = call.lineID
    }
}

/// Call history, persisted as JSON in Application Support.
///
/// Newest first, capped at `maxRecords`. Writes are synchronous and small;
/// they happen once per call.
final class CallHistoryStore: ObservableObject {
    static let shared: CallHistoryStore = {
        #if DEBUG
        // In memory: fixture records never touch the real history file.
        if FixtureMode.isActive { return CallHistoryStore(fileURL: nil, records: FixtureData.history()) }
        #endif
        return CallHistoryStore(fileURL: CallHistoryStore.defaultFileURL(), vault: .shared)
    }()

    static let maxRecords = 500

    @Published private(set) var records: [CallRecord] = []

    private let fileURL: URL?
    /// Seals the file at rest (`AtRestCrypto`); nil leaves it plain, as in
    /// tests that read the JSON back.
    private let vault: AtRestVault?

    /// The file holds history this store could not read (key not available
    /// yet, or an I/O error), so what is in memory is only what happened since.
    /// Saving waits until the file can be read and merged.
    private var loadBlocked = false
    /// A change that has not reached the disk (no key yet).
    private var pendingWrite = false

    init(fileURL: URL?, vault: AtRestVault? = nil) {
        self.fileURL = fileURL
        self.vault = vault
        records = load()
        // History from a build without encryption is sealed now.
        if vault != nil, let file = sealedFile, case .data(_, true) = file.load() { save() }
    }

    /// A store starting from `records` instead of the file's contents.
    init(fileURL: URL?, records: [CallRecord]) {
        self.fileURL = fileURL
        self.vault = nil
        self.records = records
    }

    private var sealedFile: SealedFile? {
        fileURL.map { SealedFile(url: $0, context: "store:call-history", vault: vault) }
    }

    /// After "Start fresh": set the sealed file aside and start empty.
    func setAsideUnreadable() {
        sealedFile?.setAside(stamp: String(Int(Date().timeIntervalSince1970)))
        // Whatever was waiting for the key is dropped with the data it
        // belonged to: the old key is gone, so there is nothing to merge into.
        if pendingWrite { AppLog.shared.log("history", "Dropped call history kept in memory: its key is gone") }
        pendingWrite = false
        records = load()
    }

    static func defaultFileURL() -> URL? {
        guard let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first else { return nil }
        return base.appendingPathComponent("call-history.json")
    }

    func add(_ record: CallRecord) {
        records.insert(record, at: 0)
        if records.count > Self.maxRecords {
            records.removeLast(records.count - Self.maxRecords)
        }
        save()
    }

    /// Merge the PBX's call records in; see `CallHistoryStore.merge`.
    func importServerCalls(_ calls: [PbxApiClient.ServerCall], ownExtension: String) {
        let merged = Self.merge(local: records, server: calls, ownExtension: ownExtension)
        guard merged != records else { return }
        records = merged
        save()
    }

    func remove(atOffsets offsets: IndexSet) {
        for index in offsets.sorted(by: >) where records.indices.contains(index) {
            records.remove(at: index)
        }
        save()
    }

    func clear() {
        records.removeAll()
        save()
    }

    // MARK: - Persistence

    private func load() -> [CallRecord] {
        guard let file = sealedFile else { return [] }
        switch file.load() {
        case .missing:
            loadBlocked = false
            return []
        case .locked:
            // Not readable now: never save over it. See `save`.
            loadBlocked = true
            AppLog.shared.log("history", "Call history is sealed and can't be opened yet; keeping new calls in memory")
            return []
        case .data(let data, _):
            loadBlocked = false
            do {
                return try Self.decoder.decode([CallRecord].self, from: data)
            } catch {
                // Opened fine, but not history: keep the bytes, start clean.
                AppLog.shared.log("history", "Call history is unreadable; it was left on disk and a new one started")
                file.setAside(stamp: "bad-" + String(Int(Date().timeIntervalSince1970)), evenIfPlain: true)
                if FileManager.default.fileExists(atPath: file.url.path) { loadBlocked = true }
                return []
            }
        }
    }

    /// Write what is in memory when the key and the file allow it, merging in
    /// history that was unreadable until now.
    func flushPending() {
        guard pendingWrite || loadBlocked else { return }
        save()
    }

    private func save() {
        guard let file = sealedFile else { return }
        if loadBlocked {
            guard recoverBlockedHistory(file) else {
                pendingWrite = true
                return
            }
        }
        do {
            // Readable after first unlock: a call that ends while the phone is
            // locked still has to be recorded.
            switch file.save(try Self.encoder.encode(records)) {
            case .saved:
                pendingWrite = false
            case .deferred(let reason):
                // No plaintext, ever: keep it in memory and write when the key returns.
                pendingWrite = true
                AppLog.shared.log("history", "Call history kept in memory until the key is available (\(reason))")
            case .refused:
                pendingWrite = true
                AppLog.shared.log("history", "Call history not saved: the file on disk can't be opened and was left alone")
            case .failed:
                AppLog.shared.log("history", "Could not save call history")
            }
        } catch {
            AppLog.shared.log("history", "Could not save call history: \(error)")
        }
    }

    /// Read the history that was unreadable at launch and merge it under what
    /// has happened since. False while it still cannot be read.
    private func recoverBlockedHistory(_ file: SealedFile) -> Bool {
        let onDisk: [CallRecord]
        switch file.load() {
        case .locked:
            return false
        case .missing:
            onDisk = []
        case .data(let data, _):
            guard let decoded = try? Self.decoder.decode([CallRecord].self, from: data) else { return false }
            onDisk = decoded
        }
        let known = Set(records.map(\.id))
        var merged = records + onDisk.filter { !known.contains($0.id) }
        merged.sort { $0.startedAt > $1.startedAt }
        if merged.count > Self.maxRecords { merged.removeLast(merged.count - Self.maxRecords) }
        records = merged
        loadBlocked = false
        return true
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}
