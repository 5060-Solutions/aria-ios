#if DEBUG
import AriaKit
import Foundation

// MARK: - Bootstrap

/// Installs fixture state at launch. Called from the app delegate instead of
/// the engine restore, push registration and notification setup.
enum FixtureBootstrap {
    /// Main thread, before the first view is drawn.
    @MainActor
    static func apply(scene: FixtureScene) {
        resetDefaults()
        if scene.isSignedIn {
            writeAccount(FixtureData.account)
            let fixture = FixtureData.account
            var accounts = CallingAccounts(lines: [
                CallingAccount(id: fixture.extensionId, name: fixture.displayName, number: fixture.username,
                               domain: fixture.domain, primary: true, status: .connected)
            ])
            if ProcessInfo.processInfo.arguments.contains("-FixtureTwoAccounts") {
                accounts.lines.append(CallingAccount(id: "ext-fixture-2085", name: "Support", number: "2085",
                                                     domain: "southwind.ariaroute.com", primary: false, status: .connected))
            }
            PhoneLines.shared.applyFixture(accounts)
            SipEngineManager.shared.isRegistered = true
            SipEngineManager.shared.registrationError = nil
            SipEngineManager.shared.deviceId = FixtureData.account.pbxDeviceId
            SipEngineManager.shared.isRecovering = FixtureMode.isReconnecting
        }
        installHoldForMe(scene: scene)
        installMessaging(scene: scene)
        AccountSession.shared.applyFixture(signedIn: scene.isSignedIn)
        var calls = FixtureData.calls(for: scene)
        if scene == .incomingCall, ProcessInfo.processInfo.arguments.contains("-FixtureCallerAddress") {
            calls[0].remoteUri = "sip:1002@office.example:5061;transport=tls"
            calls[0].remoteName = "1002@office.example"
        }
        if scene == .incomingCall, ProcessInfo.processInfo.arguments.contains("-FixturePrivateCaller") {
            calls[0].remoteUri = "sip:5550142@office.example"
            calls[0].remoteName = "Private"
        }
        let lines = PhoneLines.shared.snapshot
        if lines.multiple {
            for index in calls.indices {
                calls[index].assignLine(index == 0 ? lines.lines.last?.id : nil, accounts: lines)
            }
        }
        CallManager.shared.loadFixture(calls: calls)
        // Fixture launches skip the foreground refresh; this one fetches the
        // directory, which answers after a pause.
        if FixtureMode.hasLateDirectory { Task { await CompanyDirectory.shared.refresh() } }
        // Never leaves the app for the App Store.
        StoreUpdates.shared.openURL = { _ in }
        StoreUpdates.shared.applyFixture(FixtureMode.updateState(arguments: ProcessInfo.processInfo.arguments))
    }

    /// Hold for me answers from memory, and is offered unless the launch
    /// arguments turn the flag off.
    @MainActor
    private static func installHoldForMe(scene: FixtureScene) {
        let model = HoldForMeModel.shared
        model.reset()
        model.backend = FixtureHoldForMeBackend()
        model.resolveCallId = { $0.callId }
        model.setAvailable(FixtureMode.offersHoldForMe)
        model.activities = HoldActivityController(facade: FixtureActivityFacade())
        if scene == .incomingHoldReturn {
            let started = Date().addingTimeInterval(-(18 * 60))
            model.handle(.state(
                HoldWait(holdWaitId: "fx-hold-1", callId: "fx-call-1", state: "ringing", greeting: .assistant,
                         startedAt: started, stateSince: Date(), maxWaitSecs: 10800, falseAlarms: 0,
                         remote: .init(number: FixtureData.incomingCaller.uri, name: "Acme Bank"),
                         ringReason: "human", endedReason: nil),
                transcript: [
                    TranscriptLine(speaker: "assistant", text: "I'm an automated assistant for Sam."),
                    TranscriptLine(speaker: "caller", text: "Hi, this is Dana from Acme."),
                ]))
        }
        if scene == .holdWaiting {
            let started = Date().addingTimeInterval(-(12 * 60 + 34))
            model.handle(.state(
                HoldWait(holdWaitId: "fx-hold-1", callId: "fx-call-1", state: "waiting", greeting: .line,
                         startedAt: started, stateSince: started, maxWaitSecs: 10800, falseAlarms: 0,
                         remote: .init(number: "4155550142", name: nil), ringReason: nil, endedReason: nil),
                transcript: []))
        }
    }

    /// A seat with an inbox starts with it loaded, so the Messages tab is
    /// there from the first frame; the thread scene opens its conversation
    /// as a notification tap would.
    @MainActor
    private static func installMessaging(scene: FixtureScene) {
        guard FixtureMode.hasInbox else { return }
        // Anything newer than a day counts as unread.
        UserDefaults.standard.set(Date().addingTimeInterval(-86400).timeIntervalSince1970,
                                  forKey: MessageReadMarks.baselineKey)
        let service = MessagingService.shared
        service.loadFixture(inboxes: [FixtureData.inbox],
                            conversations: [FixtureData.inbox.didId: FixtureData.conversations()])
        if scene == .messagesThread {
            service.pendingThread = .init(didId: FixtureData.inbox.didId, remoteNumber: FixtureData.threadNumber)
        }
    }

    /// Start from empty settings, so a previous run or a real account on the
    /// same simulator cannot leak into a fixture.
    private static func resetDefaults() {
        guard let domain = Bundle.main.bundleIdentifier else { return }
        UserDefaults.standard.removePersistentDomain(forName: domain)
        // A preferences domain left on the simulator outside the app's
        // container (by another tool) still answers reads after the app's
        // own domain is removed. Empty values in the app's domain take
        // precedence over it, so a fixture starts signed out for sure.
        for key in [AccountSettings.Key.username, AccountSettings.Key.displayName, AccountSettings.Key.domain] {
            UserDefaults.standard.set("", forKey: key)
        }
    }

    private static func writeAccount(_ account: FixtureData.Account) {
        let defaults = UserDefaults.standard
        typealias Key = AccountSettings.Key
        defaults.set(account.username, forKey: Key.username)
        defaults.set(account.displayName, forKey: Key.displayName)
        defaults.set(account.domain, forKey: Key.domain)
        defaults.set(account.registrar, forKey: Key.registrar)
        defaults.set(account.port, forKey: Key.port)
        defaults.set(account.transport, forKey: Key.transport)
        defaults.set(account.apiUrl, forKey: Key.apiUrl)
        defaults.set(account.gatewayUrl, forKey: Key.gatewayUrl)
        defaults.set(account.voicemailNumber, forKey: Key.voicemailNumber)
        defaults.set(account.extensionId, forKey: Key.extensionId)
        defaults.set(account.tenantId, forKey: Key.tenantId)
        defaults.set(account.pbxDeviceId, forKey: Key.pbxDeviceId)
    }
}

// MARK: - Contacts

struct FixtureContactsSource: ContactsSource {
    var contacts = FixtureData.contacts
    var accessGranted = true

    var isAuthorized: Bool { accessGranted }
    func requestAccess() async throws -> Bool { accessGranted }
    func fetchContacts() throws -> [ContactEntry] { contacts }
}

// MARK: - Company directory

/// The company directory, answered after a pause: it names the call
/// scenes' callers only once the call screen is already up.
final class FixtureDirectoryBackend: DirectoryBackend, @unchecked Sendable {
    /// How long a fetch takes.
    static let delay: Duration = .seconds(7)

    func fetchDirectory(ifNoneMatch: String?) async throws -> DirectoryFetch {
        try await Task.sleep(for: Self.delay)
        var people = [
            DirectoryEntry(extensionId: "fx-ext-1", number: "1003", displayName: FixtureData.activeCaller.name,
                           numbers: [FixtureData.activeCaller.uri]),
            DirectoryEntry(extensionId: "fx-ext-2", number: "1004", displayName: FixtureData.incomingCaller.name,
                           numbers: [FixtureData.incomingCaller.uri]),
        ]
        if FixtureMode.shows(.settings) {
            let account = FixtureData.account
            people.append(DirectoryEntry(extensionId: account.extensionId, number: account.username,
                                         displayName: account.displayName,
                                         photo: DirectoryPhoto(url: "/fixture/avatar", etag: "fixture")))
        }
        return .updated(DirectoryListing(version: "fx-1", people: people), etag: "\"fx-1\"")
    }

    func fetchPhoto(path: String, size: DirectoryPhotoSize, ifNoneMatch: String?) async throws -> DirectoryPhotoFetch {
        .missing
    }
}

// MARK: - Hold for me

/// Starts and cancels waits in memory, recording each into `FixtureEvents`.
struct FixtureHoldForMeBackend: HoldForMeBackend {
    var saved = HoldSettings(greeting: .line, assistantAvailable: true, maxWaitSecs: 10800)

    private func record(_ event: String) async {
        await MainActor.run { FixtureEvents.shared.holdForMe.append(event) }
    }

    private func wait(callId: String, greeting: HoldGreeting, name: String?, state: String = "waiting") -> HoldWait {
        let now = Date()
        return HoldWait(
            holdWaitId: "fx-hold-1", callId: callId, state: state, greeting: greeting,
            startedAt: now, stateSince: now, maxWaitSecs: saved.maxWaitSecs, falseAlarms: 0,
            remote: .init(number: FixtureData.activeCaller.uri, name: name),
            ringReason: nil, endedReason: state == "ended" ? "hung_up" : nil
        )
    }

    func start(callId: String, greeting: HoldGreeting?, displayName: String?) async throws -> HoldWait {
        // No greeting sent: the PBX uses the saved default.
        let used = greeting ?? saved.greeting
        await record("holdForMe.started:\(greeting?.rawValue ?? "default")")
        return wait(callId: callId, greeting: used, name: displayName)
    }

    func cancel(callId: String, action: String) async throws -> HoldWait {
        await record("holdForMe.cancelled:\(action)")
        return wait(callId: callId, greeting: saved.greeting, name: nil, state: "ended")
    }

    func stillOnHold(callId: String) async throws -> HoldWait {
        await record("holdForMe.stillOnHold")
        return wait(callId: callId, greeting: saved.greeting, name: nil)
    }

    func openWaits() async throws -> [HoldWait] { [] }
    func settings() async throws -> HoldSettings { saved }

    func setGreeting(_ greeting: HoldGreeting) async throws -> HoldSettings {
        await record("holdForMe.greeting:\(greeting.rawValue)")
        return HoldSettings(greeting: greeting, assistantAvailable: saved.assistantAvailable, maxWaitSecs: saved.maxWaitSecs)
    }
}

/// Live Activities held in memory: fixtures never reach ActivityKit.
@MainActor
final class FixtureActivityFacade: ActivityFacade {
    private var live: Set<String> = []
    func existingIds() -> [String] { Array(live) }
    func start(_ attributes: HoldWaitAttributes, state: HoldWaitAttributes.ContentState, staleDate: Date) {
        live.insert(attributes.holdWaitId)
    }
    func update(id: String, state: HoldWaitAttributes.ContentState, staleDate: Date) {}
    func end(id: String) { live.remove(id) }
}

// MARK: - Messages

/// Texting from memory: the fixture inbox in every signed-in scene, none
/// with `-FixtureNoInbox`. Sends land in the thread.
final class FixtureMessagingBackend: MessagingBackend {
    private let hasInbox: Bool
    private var sent: [String: [PbxApiClient.MessagingMessage]] = [:]

    init(hasInbox: Bool = FixtureMode.hasInbox) {
        self.hasInbox = hasInbox
    }

    func inboxes() async throws -> [PbxApiClient.MessagingInbox] {
        hasInbox ? [FixtureData.inbox] : []
    }

    func conversations(didId: String) async throws -> [PbxApiClient.MessagingConversation] {
        hasInbox && didId == FixtureData.inbox.didId ? FixtureData.conversations() : []
    }

    func thread(didId: String, number: String) async throws -> PbxApiClient.MessagingThread {
        let canned = FixtureData.thread(number: number)
        return .init(remoteNumber: number, optedOut: canned.optedOut,
                     messages: (sent[number] ?? []) + canned.messages)
    }

    func send(didId: String, to: String, body: String, attachmentIds: [String],
              idempotencyKey: String) async throws -> PbxApiClient.MessagingMessage {
        let message = PbxApiClient.MessagingMessage(id: "fx-sent-\(idempotencyKey)", direction: "outbound", body: body,
                                                    status: "delivered", createdAt: Date(), remoteNumber: to)
        sent[to, default: []].insert(message, at: 0)
        return message
    }

    func upload(data: Data, filename: String, contentType: String) async throws -> PbxApiClient.MessagingAttachment {
        PbxApiClient.MessagingAttachment(id: "fx-att-\(UUID().uuidString.prefix(8))", contentType: contentType,
                                         sizeBytes: data.count)
    }

    func attachmentData(id: String) async throws -> Data { Data() }
    func eventStreamRequest() async throws -> URLRequest? { nil }
}

// MARK: - Call move

/// The seat's devices from memory; a move is accepted and reported moved.
struct FixtureCallMoveBackend: CallMoveBackend {
    func activeCalls() async throws -> [UserCall] { [] }
    func devices() async throws -> [UserDevice] { FixtureData.devices }
    func currentDevice(sipInstance: String) async throws -> UserDevice { FixtureData.ownDevice }
    func move(callId: String, to registrationId: String) async throws -> String { "fx-move-1" }
    func moveStatus(moveId: String) async throws -> MoveStatus { MoveStatus(status: .moved, detail: nil) }
    func eventStreamRequest() async throws -> URLRequest? { nil }
}

struct FixtureOriginateBackend: OriginateBackend {
    func devices() async throws -> [UserDevice] { FixtureData.devices }
    func placeCall(destination: String, deviceId: String) async throws -> String { "fx-call-1" }
    func status(callId: String) async throws -> PbxApiClient.OriginatedCallStatus {
        PbxApiClient.OriginatedCallStatus(status: .connected, detail: nil)
    }
}

// MARK: - Voicemail

/// In-memory mailbox. Audio is a generated silent WAV of the message's
/// length, so the real player runs and shows progress.
final class FixtureVoicemailBackend: VoicemailBackend {
    private var stored: [VoicemailService.Message]?

    init(messages: [VoicemailService.Message]? = FixtureData.voicemail()) {
        stored = messages
    }

    func messages() async throws -> [VoicemailService.Message]? { stored }

    func markRead(messageId: String) async throws {
        guard let index = stored?.firstIndex(where: { $0.id == messageId }) else { return }
        stored?[index].read = true
    }

    func delete(messageId: String) async throws {
        stored?.removeAll { $0.id == messageId }
    }

    func audioFile(messageId: String) async throws -> URL {
        let seconds = stored?.first { $0.id == messageId }?.durationSecs ?? 10
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("fixture-vm-\(messageId)-\(UUID().uuidString).wav")
        try Self.silentWav(seconds: seconds).write(to: url)
        return url
    }

    func reset() {}

    /// 8 kHz 16-bit mono PCM silence.
    static func silentWav(seconds: Int, sampleRate: Int = 8000) -> Data {
        let dataSize = UInt32(max(1, seconds) * sampleRate * 2)
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: Array("RIFF".utf8)); append(UInt32(36) + dataSize)
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8)); append(UInt32(16))
        append(UInt16(1)); append(UInt16(1))
        append(UInt32(sampleRate)); append(UInt32(sampleRate * 2))
        append(UInt16(2)); append(UInt16(16))
        data.append(contentsOf: Array("data".utf8)); append(dataSize)
        data.append(Data(count: Int(dataSize)))
        return data
    }
}
#endif
