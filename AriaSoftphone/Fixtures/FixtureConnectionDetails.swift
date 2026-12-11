#if DEBUG
import Foundation

extension ConnectionDetails.Source {
    /// A healthy connection for fixture mode and the connection-sheet
    /// screenshot: registered over Wi-Fi, a call on Opus with SRTP (without,
    /// in the unencrypted in-call scene) and plausible media stats.
    static let fixture = ConnectionDetails.Source(
        state: { SipEngineManager.shared.connectionState },
        account: { AccountSettings.load() },
        deviceId: { SipEngineManager.shared.deviceId },
        lastError: { nil },
        network: {
            NetworkPath(isSatisfied: true, interfaces: ["en0"], addresses: ["192.168.1.42"])
        },
        activeCallId: { CallManager.shared.activeCall?.callId ?? "fixture-call" },
        isEncrypted: { callId in CallManager.shared.registry.call(engineCallId: callId)?.isEncrypted ?? true },
        mediaStats: { _ in
            // Grows with time so the live view ticks like a real call.
            let seconds = UInt64(Date().timeIntervalSince(fixtureStart))
            let base: UInt64 = 6_120 + seconds * 50
            return MediaStats(packetsSent: base, packetsReceived: base - 7,
                              bytesSent: base * 160, bytesReceived: (base - 7) * 160,
                              jitterMs: 3.4, packetLoss: 7, rttMs: 38.0)
        },
        // As the core reports them: the SRV target as host:port, and the
        // codec by its SDP name.
        gatewayNode: { "gw1.push.ariaroute.com:443" },
        codec: { _ in CodecPreferences.displayName(sdpName: "opus") }
    )

    private static let fixtureStart = Date()
}

extension CallStats {
    /// A healthy Opus call for fixture mode and screenshots, counting up
    /// like a real one.
    static func fixture(callId: String) -> CallStats {
        let seconds = UInt64(Date().timeIntervalSince(fixtureStart))
        let packets: UInt64 = 6_120 + seconds * 50
        return CallStats(
            callId: callId, codec: "opus", clockRate: 48_000, encrypted: true, onHold: false,
            packetsSent: packets, packetsReceived: packets - 7,
            bytesSent: packets * 160, bytesReceived: (packets - 7) * 160,
            packetsExpected: packets, packetsLost: 7, lossPercent: 0.1, recentLossPercent: 0,
            jitterMs: 3.4, sentPerSecond: 50, receivedPerSecond: 50,
            micGaps: 2, lateSends: 0, cpuPercent: 9.5, heavyLoad: false,
            msSinceLastPacket: 12, rttMs: nil,
            remoteAddress: "203.0.113.20:31044", localPort: 40_002, mos: 4.4, quality: .good
        )
    }

    private static let fixtureStart = Date()
}
#endif
