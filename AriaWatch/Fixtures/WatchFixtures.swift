#if DEBUG
import AriaKit
import Foundation

/// Canned data for screenshots: launch with `-WatchFixtures`.
enum WatchFixtures {
    static var enabled: Bool { ProcessInfo.processInfo.arguments.contains("-WatchFixtures") }

    static let pbx = FixtureWatchPBX()
}

final class FixtureWatchPBX: WatchPBX {
    func signOut() async {}

    private var dnd = false
    private var forwardList = [
        PbxApiClient.CallForward(id: "fx-busy", forwardType: .busy, destination: "+13035550100",
                                 ringTimeoutSecs: 20, enabled: true),
    ]

    func features() async throws -> PbxApiClient.ExtensionFeatures {
        PbxApiClient.ExtensionFeatures(doNotDisturb: dnd)
    }

    func setDoNotDisturb(_ enabled: Bool) async throws { dnd = enabled }

    func forwards() async throws -> [PbxApiClient.CallForward] { forwardList }

    func createForward(type: PbxApiClient.ForwardType, destination: String, ringTimeoutSecs: Int,
                       enabled: Bool) async throws -> PbxApiClient.CallForward {
        let forward = PbxApiClient.CallForward(id: "fx-\(type.rawValue)", forwardType: type, destination: destination,
                                               ringTimeoutSecs: ringTimeoutSecs, enabled: enabled)
        forwardList.append(forward)
        return forward
    }

    func updateForward(id: String, destination: String, ringTimeoutSecs: Int,
                       enabled: Bool) async throws -> PbxApiClient.CallForward {
        guard let index = forwardList.firstIndex(where: { $0.id == id }) else { throw URLError(.badURL) }
        forwardList[index] = PbxApiClient.CallForward(
            id: id, forwardType: forwardList[index].forwardType, destination: destination,
            ringTimeoutSecs: ringTimeoutSecs, enabled: enabled)
        return forwardList[index]
    }

    func devices() async throws -> [UserDevice] {
        [
            UserDevice(registrationId: "fx-iphone", label: "iPhone", userAgent: "Aria iOS", transport: "tls",
                       online: true, canPlaceCalls: true),
            UserDevice(registrationId: "fx-desk", label: "Desk phone", userAgent: "Yealink T54W", transport: "udp",
                       online: true, canPlaceCalls: true),
        ]
    }

    func placeCall(destination: String, deviceId: String) async throws -> String { "fx-call" }

    func callStatus(callId: String) async throws -> PbxApiClient.OriginatedCallStatus {
        PbxApiClient.OriginatedCallStatus(status: .ringing, detail: nil)
    }

    func voicemailMessages() async throws -> [PbxApiClient.VoicemailMessage]? {
        let now = Date()
        return [
            PbxApiClient.VoicemailMessage(
                id: "vm1", boxId: "b1", callerId: "+13035550100", durationSecs: 42, read: false,
                createdAt: now.addingTimeInterval(-1_200),
                transcription: "Hi, it's Ann from the Denver office. Can you call me back about the Thursday "
                    + "install? I need to confirm the time before noon."),
            PbxApiClient.VoicemailMessage(
                id: "vm2", boxId: "b1", callerId: "102", durationSecs: 9, read: true,
                createdAt: now.addingTimeInterval(-86_400), transcription: nil),
        ]
    }

    func markVoicemailRead(id: String) async throws {}
    func deleteVoicemail(id: String) async throws {}

    func downloadVoicemailAudio(id: String) async throws -> URL {
        // Half a second of silence: 8 kHz, 16-bit mono PCM.
        let samples = 4_000
        var wav = Data("RIFF".utf8)
        func le32(_ value: UInt32) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
        func le16(_ value: UInt16) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
        wav += le32(UInt32(36 + samples * 2)) + Data("WAVEfmt ".utf8) + le32(16) + le16(1) + le16(1)
        wav += le32(8_000) + le32(16_000) + le16(2) + le16(16) + Data("data".utf8) + le32(UInt32(samples * 2))
        wav += Data(count: samples * 2)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("fixture-\(id).wav")
        try wav.write(to: url)
        return url
    }

    func inboxes() async throws -> [PbxApiClient.MessagingInbox] {
        [PbxApiClient.MessagingInbox(didId: "fx-did", number: "+13035550142", lastInboundAt: nil, enabled: true)]
    }

    func conversations(didId: String) async throws -> [PbxApiClient.MessagingConversation] {
        let now = Date()
        return [
            PbxApiClient.MessagingConversation(
                remoteNumber: "+13035550100", messageCount: 3, lastBody: "Are we still on for 3?",
                lastDirection: "inbound", lastStatus: "received", lastAt: now.addingTimeInterval(-300),
                lastHasMedia: false, optedOut: false),
            PbxApiClient.MessagingConversation(
                remoteNumber: "+13035550177", messageCount: 1, lastBody: "STOP", lastDirection: "inbound",
                lastStatus: "received", lastAt: now.addingTimeInterval(-86_400), lastHasMedia: false,
                optedOut: true),
        ]
    }

    func thread(didId: String, number: String) async throws -> PbxApiClient.MessagingThread {
        let now = Date()
        func message(_ id: String, _ direction: String, _ body: String, minutesAgo: Double)
            -> PbxApiClient.MessagingMessage {
            PbxApiClient.MessagingMessage(
                id: id, direction: direction, body: body,
                status: direction == "inbound" ? "received" : "delivered",
                createdAt: now.addingTimeInterval(-minutesAgo * 60), remoteNumber: number)
        }
        return PbxApiClient.MessagingThread(remoteNumber: number, optedOut: number == "+13035550177", messages: [
            message("m3", "inbound", "Are we still on for 3?", minutesAgo: 5),
            message("m2", "outbound", "Yes, Room B.", minutesAgo: 30),
            message("m1", "inbound", "Morning! Can we meet today?", minutesAgo: 90),
        ])
    }

    func send(didId: String, to: String, body: String, idempotencyKey: String) async throws {}

    func chatConversations() async throws -> [PbxApiClient.ChatConversation] {
        let now = Date()
        return [
            PbxApiClient.ChatConversation(
                peerId: "fx-sam", extensionNumber: "102", displayName: "Sam Ortiz",
                lastMessagePreview: "Can you cover the front desk at 2?",
                lastMessageAt: now.addingTimeInterval(-420), lastMessageFromMe: false, unreadCount: 2),
            PbxApiClient.ChatConversation(
                peerId: "fx-ann", extensionNumber: "105", displayName: nil, lastMessagePreview: "Thanks!",
                lastMessageAt: now.addingTimeInterval(-7_200), lastMessageFromMe: true, unreadCount: 0),
        ]
    }

    func chatMessages(peerId: String, limit: Int) async throws -> [PbxApiClient.ChatMessage] {
        let now = Date()
        func message(_ id: String, fromPeer: Bool, _ body: String, minutesAgo: Double) -> PbxApiClient.ChatMessage {
            PbxApiClient.ChatMessage(
                id: id, tenantId: "fx-tenant", fromExtensionId: fromPeer ? peerId : "fx-me",
                toExtensionId: fromPeer ? "fx-me" : peerId, body: body, isRead: true,
                createdAt: now.addingTimeInterval(-minutesAgo * 60))
        }
        return [
            message("c3", fromPeer: true, "Can you cover the front desk at 2?", minutesAgo: 7),
            message("c2", fromPeer: false, "Sure, after the 1:30 call.", minutesAgo: 20),
            message("c1", fromPeer: true, "Are you in today?", minutesAgo: 45),
        ]
    }

    func sendChat(peerId: String, body: String, clientMessageId: String) async throws -> PbxApiClient.ChatMessage {
        PbxApiClient.ChatMessage(id: "fx-sent-\(UUID().uuidString)", tenantId: "fx-tenant", fromExtensionId: "fx-me",
                                 toExtensionId: peerId, body: body, isRead: true, createdAt: Date())
    }

    func markChatRead(id: String) async throws {}

    func directory(ifNoneMatch: String?) async throws -> DirectoryFetch {
        .updated(DirectoryListing(version: "fixture", people: [
            DirectoryEntry(extensionId: "fx-1", number: "1001", displayName: "Front Desk", kind: .person),
            DirectoryEntry(extensionId: "fx-2", number: "1002", displayName: "Jordan Lee", title: "Support",
                           kind: .person),
            DirectoryEntry(extensionId: "fx-9", number: "2000", displayName: "Sales", kind: .ringGroup),
        ]), etag: nil)
    }

    func directoryPhoto(path: String, size: DirectoryPhotoSize, ifNoneMatch: String?) async throws -> DirectoryPhotoFetch {
        .missing
    }

    func recentCalls(limit: Int) async throws -> [PbxApiClient.ServerCall] {
        let now = Date()
        func call(_ id: String, _ direction: String, _ number: String, _ name: String?,
                  _ disposition: String, minutesAgo: Double) -> PbxApiClient.ServerCall {
            let inbound = direction == "inbound"
            return PbxApiClient.ServerCall(
                id: id, direction: direction,
                fromUri: inbound ? "sip:\(number)@pbx" : "sip:101@pbx",
                toUri: inbound ? "sip:101@pbx" : "sip:\(number)@pbx",
                fromNumber: inbound ? number : nil, fromName: inbound ? name : nil,
                toNumber: inbound ? nil : number, toName: inbound ? nil : name,
                disposition: disposition, startedAt: now.addingTimeInterval(-minutesAgo * 60),
                answeredAt: nil, endedAt: nil, durationSecs: 30)
        }
        return [
            call("1", "inbound", "+13035550100", "Ann Lee", "no_answer", minutesAgo: 12),
            call("2", "outbound", "102", "Sam Ortiz", "answered", minutesAgo: 95),
            call("3", "inbound", "+13035550177", nil, "answered", minutesAgo: 300),
        ]
    }
}
#endif
