import XCTest
@testable import AriaSoftphone

final class FixtureModeTests: XCTestCase {
    // MARK: Launch arguments

    func testInactiveWithoutAFixtureArgument() {
        let parsed = FixtureMode.parse(["AriaSoftphone", "-FixtureScene", "in-call"])
        XCTAssertFalse(parsed.isActive)
    }

    func testEitherArgumentActivates() {
        XCTAssertTrue(FixtureMode.parse(["app", "-UITestMode"]).isActive)
        XCTAssertTrue(FixtureMode.parse(["app", "-ScreenshotMode"]).isActive)
    }

    func testSceneDefaultsToDialer() {
        XCTAssertEqual(FixtureMode.parse(["app", "-UITestMode"]).scene, .dialer)
        XCTAssertEqual(FixtureMode.parse(["app", "-UITestMode", "-FixtureScene"]).scene, .dialer)
        XCTAssertEqual(FixtureMode.parse(["app", "-UITestMode", "-FixtureScene", "nope"]).scene, .dialer)
    }

    func testSceneIsReadByScreenshotName() {
        let parsed = FixtureMode.parse(["app", "-ScreenshotMode", "-FixtureScene", "in-call-two-calls"])
        XCTAssertEqual(parsed.scene, .inCallTwoCalls)
    }

    func testTheTestHostIsNotInFixtureMode() {
        XCTAssertFalse(FixtureMode.isActive)
        XCTAssertNil(FixtureMode.scene)
    }

    // MARK: Scenes

    func testScenesFollowTheDesignSpecNumbering() {
        let names = FixtureScene.allCases.map { "\($0.number)-\($0.rawValue)" }
        XCTAssertEqual(names, [
            "01-onboarding", "02-dialer", "03-dialer-number", "04-incoming-call", "05-in-call",
            "06-in-call-two-calls", "07-history", "08-contacts", "09-voicemail",
            "10-voicemail-playing", "11-settings", "12-forwarding", "13-connection-sheet",
            "14-messages", "15-messages-thread",
            "05-in-call-unencrypted", "05-in-call-hold-for-me", "02-hold-waiting", "04-incoming-hold-return",
            "04-call-waiting", "05-move-to", "04-incoming-coming-back",
        ])
    }

    func testEachSceneOpensOnItsTab() {
        XCTAssertEqual(AppTab(fixtureScene: .messages), .messages)
        XCTAssertEqual(AppTab(fixtureScene: .messagesThread), .messages)
        XCTAssertEqual(AppTab(fixtureScene: .callWaiting), .dialer)
        XCTAssertEqual(AppTab(fixtureScene: .moveTo), .dialer)
        XCTAssertEqual(AppTab(fixtureScene: .history), .history)
    }

    func testOnlyOnboardingIsSignedOut() {
        XCTAssertEqual(FixtureScene.allCases.filter { !$0.isSignedIn }, [.onboarding])
    }

    // MARK: Calls

    func testIncomingSceneRingsOneCall() {
        let calls = FixtureData.calls(for: .incomingCall)
        XCTAssertEqual(calls.map(\.state), [.incoming])
        var registry = CallRegistry()
        calls.forEach { registry.add($0) }
        XCTAssertEqual(registry.foreground?.state, .incoming)
    }

    func testInCallSceneHasOneTalkingCall() {
        var registry = CallRegistry()
        FixtureData.calls(for: .inCall).forEach { registry.add($0) }
        XCTAssertNotNil(registry.talking?.callId)
        XCTAssertTrue(registry.background.isEmpty)
        XCTAssertGreaterThan(registry.talking?.duration ?? 0, 60)
    }

    func testUnencryptedSceneHasTheSameTalkingCall() {
        let calls = FixtureData.calls(for: .inCallUnencrypted)
        XCTAssertEqual(calls.map(\.state), [.connected])
        XCTAssertEqual(calls.first?.remoteName, FixtureData.activeCaller.name)
        XCTAssertEqual(calls.first?.isEncrypted, false)
        XCTAssertEqual(FixtureData.calls(for: .inCall).first?.isEncrypted, true)
        XCTAssertEqual(FixtureMode.parse(["app", "-UITestMode", "-FixtureScene", "in-call-unencrypted"]).scene,
                       .inCallUnencrypted)
    }

    func testTwoCallSceneHoldsTheOlderAndCanSwap() {
        var registry = CallRegistry()
        FixtureData.calls(for: .inCallTwoCalls).forEach { registry.add($0) }
        XCTAssertEqual(registry.count, 2)
        let held = registry.calls[0], talking = registry.calls[1]
        XCTAssertTrue(held.isOnHold)
        XCTAssertEqual(registry.foreground?.uuid, talking.uuid)
        XCTAssertTrue(registry.canSwap(active: talking.uuid, held: held.uuid))
        XCTAssertNotNil(registry.attendedTransferPair)
    }

    func testCallWaitingRingsASecondCallOverATalkingOne() {
        var registry = CallRegistry()
        FixtureData.calls(for: .callWaiting).forEach { registry.add($0) }
        XCTAssertEqual(registry.count, 2)
        XCTAssertEqual(registry.foreground?.state, .incoming, "the ringing call takes the screen")
        XCTAssertEqual(registry.foreground?.remoteName, FixtureData.incomingCaller.name)
        XCTAssertEqual(registry.background.map(\.state), [.connected])
        XCTAssertEqual(registry.background.first?.isOnHold, false, "still talking while it rings")
        XCTAssertNil(registry.attendedTransferPair, "plain call waiting, not a transfer")
    }

    func testMoveToSceneHasOneTalkingCall() {
        var registry = CallRegistry()
        FixtureData.calls(for: .moveTo).forEach { registry.add($0) }
        XCTAssertEqual(registry.count, 1)
        XCTAssertNotNil(registry.talking?.callId)
    }

    func testOtherScenesHaveNoCalls() {
        XCTAssertTrue(FixtureData.calls(for: .dialer).isEmpty)
        XCTAssertTrue(FixtureData.calls(for: .history).isEmpty)
    }

    // MARK: Data

    func testHistoryIsNewestFirstWithMissedCalls() {
        let history = FixtureData.history()
        XCTAssertEqual(history.map(\.startedAt), history.map(\.startedAt).sorted(by: >))
        XCTAssertTrue(history.contains { $0.isMissed })
    }

    func testHistoryStoreFromRecordsDoesNotLoadOrSave() {
        let store = CallHistoryStore(fileURL: nil, records: FixtureData.history())
        XCTAssertEqual(store.records.count, FixtureData.history().count)
        store.clear()
        XCTAssertTrue(store.records.isEmpty)
    }

    func testFixtureContactsAllHaveNumbers() async throws {
        let source = FixtureContactsSource()
        let granted = try await source.requestAccess()
        XCTAssertTrue(granted)
        let contacts = try source.fetchContacts()
        XCTAssertFalse(contacts.isEmpty)
        XCTAssertTrue(contacts.allSatisfy { !$0.phoneNumbers.isEmpty })
        XCTAssertTrue(contacts.contains { $0.isFavorite })
    }

    func testRefusedContactsAccess() async throws {
        let granted = try await FixtureContactsSource(accessGranted: false).requestAccess()
        XCTAssertFalse(granted)
    }

    // MARK: Messages

    /// The real app shows Messages whenever the account has an inbox, so the
    /// fixture seat has one in every signed-in scene: the tab bar and the
    /// sidebar do not change from one scene to the next.
    func testEverySignedInSceneHasAnInbox() {
        XCTAssertEqual(FixtureScene.allCases.filter { !$0.hasMessaging }, [.onboarding])
        for scene in FixtureScene.allCases where scene.isSignedIn {
            XCTAssertTrue(FixtureMode.hasInbox(scene: scene, arguments: ["-UITestMode"]), "\(scene)")
        }
        XCTAssertFalse(FixtureMode.hasInbox(scene: .onboarding, arguments: ["-UITestMode"]))
    }

    func testNoInboxArgumentTakesTheInboxAway() {
        for scene in FixtureScene.allCases {
            XCTAssertFalse(FixtureMode.hasInbox(scene: scene, arguments: ["-UITestMode", FixtureMode.noInboxArgument]),
                           "\(scene)")
        }
    }

    @MainActor
    func testMessagingFixtureLoadsTheInboxAndThread() async {
        let service = MessagingService(backend: FixtureMessagingBackend(hasInbox: true),
                                       readMarks: MessageReadMarks(defaults: UserDefaults(suiteName: "fixture-msg-\(UUID())")!))
        await service.refresh()
        XCTAssertTrue(service.hasInbox)
        let conversations = service.conversations[FixtureData.inbox.didId] ?? []
        XCTAssertEqual(conversations.map(\.lastAt), conversations.map(\.lastAt).sorted(by: >), "newest first")
        XCTAssertEqual(conversations.first?.remoteNumber, FixtureData.threadNumber)

        let key = MessagingService.ThreadKey(didId: FixtureData.inbox.didId, remoteNumber: FixtureData.threadNumber)
        await service.loadThread(key)
        let messages = service.threads[key]?.messages ?? []
        XCTAssertGreaterThan(messages.count, 2)
        XCTAssertEqual(messages.map(\.createdAt), messages.map(\.createdAt).sorted(by: >), "newest first, as the server sends")
        XCTAssertTrue(messages.contains { $0.isOutbound } && messages.contains { !$0.isOutbound })
    }

    @MainActor
    func testSeatWithoutAnInboxHasNoMessages() async {
        let service = MessagingService(backend: FixtureMessagingBackend(hasInbox: false),
                                       readMarks: MessageReadMarks(defaults: UserDefaults(suiteName: "fixture-msg-\(UUID())")!))
        await service.refresh()
        XCTAssertFalse(service.hasInbox, "no Messages tab with -FixtureNoInbox")
    }

    // MARK: Call move

    func testMoveTargetsAreTheOtherOnlineDevices() async throws {
        let backend = FixtureCallMoveBackend()
        let own = try await backend.currentDevice(sipInstance: "x")
        let targets = CallMoveRules.targets(try await backend.devices(), ownRegistrationId: own.registrationId)
        XCTAssertEqual(targets.map(\.displayName), ["Desk phone", "Aria on Mac"])
    }

    // MARK: Voicemail

    @MainActor
    func testVoicemailServiceLoadsMarksAndDeletesThroughItsBackend() async {
        let service = VoicemailService(backend: FixtureVoicemailBackend())
        await service.refresh()
        XCTAssertEqual(service.messages.count, 4)
        XCTAssertEqual(service.unreadCount, 2)
        XCTAssertTrue(service.messages.contains { $0.transcription != nil })

        let first = service.messages[0]
        await service.markRead(first)
        XCTAssertEqual(service.unreadCount, 1)

        await service.delete(first)
        XCTAssertEqual(service.messages.count, 3)
        await service.refresh()
        XCTAssertEqual(service.messages.count, 3, "the backend remembers the delete")
    }

    @MainActor
    func testNoMailbox() async {
        let service = VoicemailService(backend: FixtureVoicemailBackend(messages: nil))
        await service.refresh()
        XCTAssertFalse(service.hasMailbox)
        XCTAssertTrue(service.messages.isEmpty)
    }

    func testFixtureAudioIsAPlayableWavOfTheMessageLength() async throws {
        let backend = FixtureVoicemailBackend()
        let url = try await backend.audioFile(messageId: "vm-1")
        defer { try? FileManager.default.removeItem(at: url) }
        let player = try AVAudioPlayerProbe(url: url)
        XCTAssertEqual(player.duration, 38, accuracy: 0.1)
    }
}

import AVFoundation

/// Opens a file with AVAudioPlayer, as the voicemail player does.
private struct AVAudioPlayerProbe {
    let duration: TimeInterval
    init(url: URL) throws {
        duration = try AVAudioPlayer(contentsOf: url).duration
    }
}

/// The fixture-mode call actions only run when the app was launched with a
/// fixture argument, which the test host is not; their registry logic is
/// exercised through the same `CallRegistry` rules the fixtures rely on.
final class FixtureConferenceTests: XCTestCase {
    func testTwoCallSceneCanMerge() {
        var registry = CallRegistry()
        FixtureData.calls(for: .inCallTwoCalls).forEach { registry.add($0) }
        XCTAssertNotNil(registry.mergePair)
        XCTAssertTrue(registry.conference.isEmpty)
    }
}
