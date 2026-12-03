import Foundation

/// One call recording: a 16-bit PCM WAV file the core wrote.
struct CallRecording: Codable, Identifiable, Equatable {
    let id: UUID
    /// The file's name inside the recordings directory. Only the name is
    /// stored: the app container's path changes between installs.
    let fileName: String
    /// The engine call id while the call is up; matches the recording to its
    /// call when it stops.
    let callId: String
    let remoteUri: String
    let remoteName: String?
    let startedAt: Date
    /// Nil while recording.
    var endedAt: Date?
    /// Where the file is; set by the store that lists it.
    var url: URL

    enum CodingKeys: String, CodingKey {
        case id, fileName, callId, remoteUri, remoteName, startedAt, endedAt
    }

    init(id: UUID, fileName: String, callId: String, remoteUri: String, remoteName: String?,
         startedAt: Date, endedAt: Date?, url: URL) {
        self.id = id
        self.fileName = fileName
        self.callId = callId
        self.remoteUri = remoteUri
        self.remoteName = remoteName
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.url = url
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        fileName = try c.decode(String.self, forKey: .fileName)
        callId = try c.decode(String.self, forKey: .callId)
        remoteUri = try c.decode(String.self, forKey: .remoteUri)
        remoteName = try c.decodeIfPresent(String.self, forKey: .remoteName)
        startedAt = try c.decode(Date.self, forKey: .startedAt)
        endedAt = try c.decodeIfPresent(Date.self, forKey: .endedAt)
        url = URL(fileURLWithPath: fileName)
    }

    var displayName: String {
        if let name = remoteName, !name.isEmpty { return name }
        return remoteUri
    }

    var isInProgress: Bool { endedAt == nil }

    /// Length, from the timestamps; zero while recording.
    var duration: TimeInterval {
        guard let endedAt = endedAt else { return 0 }
        return max(0, endedAt.timeIntervalSince(startedAt))
    }
}

/// Call recordings in Application Support/Recordings, with a small JSON index
/// beside them for who and when.
///
/// Recording a call is the user's choice and theirs to disclose: the first
/// recording waits until they have accepted the disclosure
/// (`disclosureAccepted`), which the UI shows.
///
/// Recordings are sealed at rest (`AtRestCrypto`): each WAV is encrypted in
/// place a moment after the core closes it, files from an earlier build are
/// sealed by a sweep at launch, and the index is sealed too. Playback and
/// sharing decrypt on demand; nothing plaintext is written except the export
/// the user asked for, in a temporary folder cleared at the next launch.
final class RecordingsStore: ObservableObject {
    static let shared = RecordingsStore(
        directory: RecordingsStore.defaultDirectory(),
        defaults: .standard,
        vault: .shared
    )

    static let disclosureKey = "recordingDisclosureAccepted"

    /// Newest first.
    @Published private(set) var recordings: [CallRecording] = []

    let directory: URL?
    private let defaults: UserDefaults
    private let now: () -> Date
    private let vault: AtRestVault?
    private let sealQueue = DispatchQueue(label: "com.solutions5060.aria.recordings-seal", qos: .utility)
    /// How long after a file was last written the sweep leaves it alone: the
    /// core may still be writing it.
    static let settleInterval: TimeInterval = 10

    init(directory: URL?, defaults: UserDefaults, now: @escaping () -> Date = Date.init,
         vault: AtRestVault? = nil) {
        self.directory = directory
        self.defaults = defaults
        self.now = now
        self.vault = vault
        Self.purgeExports()
        recordings = load()
        if vault != nil {
            // An index from a build without encryption is sealed now.
            if case .data(_, true)? = indexFile?.load() { save() }
            sealSettled(after: 0)
        }
    }

    static func defaultDirectory() -> URL? {
        FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("Recordings", isDirectory: true)
    }

    // MARK: Disclosure

    /// Whether the user has confirmed they will tell the other party a call
    /// is recorded (required by law in many places).
    var disclosureAccepted: Bool {
        defaults.bool(forKey: Self.disclosureKey)
    }

    func acceptDisclosure() {
        defaults.set(true, forKey: Self.disclosureKey)
        objectWillChange.send()
    }

    // MARK: Recording lifecycle

    enum StoreError: LocalizedError {
        case unavailable

        var errorDescription: String? {
            "There is no room to store recordings on this iPhone."
        }
    }

    /// A new, in-progress entry and the file the core should write to.
    func begin(callId: String, remoteUri: String, remoteName: String?) throws -> CallRecording {
        guard let directory = directory else { throw StoreError.unavailable }
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        )
        let started = now()
        let id = UUID()
        let fileName = "\(Self.fileStamp(started))-\(id.uuidString.prefix(8)).wav"
        let recording = CallRecording(
            id: id, fileName: fileName, callId: callId, remoteUri: remoteUri,
            remoteName: remoteName, startedAt: started, endedAt: nil,
            url: directory.appendingPathComponent(fileName)
        )
        update { $0.insert(recording, at: 0) }
        return recording
    }

    /// Close the in-progress recording of `callId`, if there is one. `path`
    /// is what the core returned from `stop_recording`, or nil when the call
    /// ended (the core stopped it then).
    func finish(callId: String, path: String?) {
        guard recordings.contains(where: { $0.callId == callId && $0.isInProgress }) else { return }
        let ended = now()
        update { list in
            for index in list.indices where list[index].callId == callId && list[index].isInProgress {
                list[index].endedAt = ended
            }
        }
        // The core closes the file as the call stops; give it a moment.
        if vault != nil { sealSettled(after: Self.settleInterval + 1) }
    }

    /// Drop an entry whose recording never started.
    func discard(_ recording: CallRecording) {
        try? FileManager.default.removeItem(at: recording.url)
        update { $0.removeAll { $0.id == recording.id } }
    }

    func delete(_ recording: CallRecording) {
        discard(recording)
    }

    /// Remove every recording, e.g. on sign out.
    func clear() {
        for recording in recordings {
            try? FileManager.default.removeItem(at: recording.url)
        }
        update { $0.removeAll() }
    }

    /// Whether the recording's file is there.
    func isAvailable(_ recording: CallRecording) -> Bool {
        FileManager.default.fileExists(atPath: recording.url.path)
    }

    private func context(for recording: CallRecording) -> String {
        "recording:\(recording.fileName)"
    }

    /// The recording's audio, decrypted in memory, for playback.
    func audioData(for recording: CallRecording) throws -> Data {
        try AtRestCrypto.readPlain(fileAt: recording.url, key: vault?.key(), context: context(for: recording))
    }

    /// A plaintext copy for the share sheet, in a temporary folder that is
    /// cleared at the next launch. The one place decrypted audio is written.
    func exportCopy(of recording: CallRecording) throws -> URL {
        let folder = Self.exportsDirectory
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUnlessOpen]
        )
        let destination = folder.appendingPathComponent(recording.fileName)
        try AtRestCrypto.exportPlain(
            fileAt: recording.url, to: destination,
            key: vault?.key(), context: context(for: recording)
        )
        return destination
    }

    static var exportsDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("recording-exports", isDirectory: true)
    }

    static func purgeExports() {
        try? FileManager.default.removeItem(at: exportsDirectory)
    }

    // MARK: Sealing

    /// Seal every finished recording that is still plain and has not been
    /// written to for `settleInterval`. Runs on its own queue; a recording
    /// that cannot be sealed (key unavailable, disk full) stays plain and is
    /// tried again at the next launch or the next call.
    func sealSettled(after delay: TimeInterval) {
        guard let vault, let directory else { return }
        sealQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            let fileManager = FileManager.default
            let names = (try? fileManager.contentsOfDirectory(atPath: directory.path)) ?? []
            for name in names {
                if name.hasSuffix(".enc-tmp") {
                    // Left by a crash mid-seal; the original is still there.
                    let leftover = directory.appendingPathComponent(name)
                    let age = (try? fileManager.attributesOfItem(atPath: leftover.path))?[.modificationDate] as? Date
                    if let age, self.now().timeIntervalSince(age) > Self.settleInterval {
                        try? fileManager.removeItem(at: leftover)
                    }
                    continue
                }
                guard name.hasSuffix(".wav") else { continue }
                let url = directory.appendingPathComponent(name)
                let modified = (try? fileManager.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
                if let modified, self.now().timeIntervalSince(modified) < Self.settleInterval { continue }
                guard let key = vault.key() else { return }
                do {
                    try AtRestCrypto.sealInPlace(fileAt: url, key: key, context: "recording:\(name)")
                } catch {
                    AppLog.shared.log("recording", "Could not seal a recording: \(error)")
                }
            }
        }
    }

    /// Blocks until the sealing queued so far has run. For tests.
    func waitForSealing() {
        sealQueue.sync {}
    }

    /// After "Start fresh": set the sealed files and index aside, never
    /// delete them, so a new key starts clean.
    func setAsideUnreadable() {
        guard let directory else { return }
        let stamp = String(Int(now().timeIntervalSince1970))
        let fileManager = FileManager.default
        for name in (try? fileManager.contentsOfDirectory(atPath: directory.path)) ?? [] where name.hasSuffix(".wav") {
            let url = directory.appendingPathComponent(name)
            if AtRestCrypto.isSealed(fileAt: url) {
                try? fileManager.moveItem(at: url, to: url.appendingPathExtension("unreadable-" + stamp))
            }
        }
        if let indexFile { indexFile.setAside(stamp: stamp) }
        recordings = load()
    }

    // MARK: Persistence

    private var indexFile: SealedFile? {
        directory.map { SealedFile(url: $0.appendingPathComponent("index.json"), context: "store:recordings-index", vault: vault) }
    }

    private func update(_ change: (inout [CallRecording]) -> Void) {
        var list = recordings
        change(&list)
        recordings = list
        save()
    }

    private func load() -> [CallRecording] {
        guard let directory = directory, let indexFile = indexFile,
              case .data(let data, _) = indexFile.load(),
              let decoded = try? Self.decoder.decode([CallRecording].self, from: data) else {
            return []
        }

        let fileManager = FileManager.default
        return decoded.compactMap { entry in
            var entry = entry
            entry.url = directory.appendingPathComponent(entry.fileName)
            // A file deleted outside the app has nothing left to list.
            guard fileManager.fileExists(atPath: entry.url.path) else { return nil }
            // An entry left open by a crash or kill mid-call: the core
            // finished the file when its call ended; mark it ended.
            if entry.endedAt == nil {
                let modified = (try? fileManager.attributesOfItem(atPath: entry.url.path))?[.modificationDate] as? Date
                entry.endedAt = modified ?? entry.startedAt
            }
            return entry
        }
    }

    private func save() {
        guard let indexFile = indexFile else { return }
        do {
            let data = try Self.encoder.encode(recordings)
            if !indexFile.save(data) {
                AppLog.shared.log("recording", "Could not save the recordings index")
            }
        } catch {
            AppLog.shared.log("recording", "Could not save the recordings index: \(error)")
        }
    }

    private static func fileStamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return "call-" + formatter.string(from: date)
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
