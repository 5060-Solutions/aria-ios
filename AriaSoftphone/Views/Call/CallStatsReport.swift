import Foundation

/// What kind of network the phone is on, for the stats sheet's Network row.
enum CallNetworkKind: Equatable {
    case wifi, cellular, wired, other
    /// No usable network.
    case offline

    /// From what `NWPath.usesInterfaceType` says. Wi-Fi wins when several
    /// are up, as it does for the call's traffic.
    init(isSatisfied: Bool, wifi: Bool, cellular: Bool, wired: Bool) {
        guard isSatisfied else {
            self = .offline
            return
        }
        if wifi {
            self = .wifi
        } else if wired {
            self = .wired
        } else if cellular {
            self = .cellular
        } else {
            self = .other
        }
    }

    var label: String {
        switch self {
        case .wifi: return "Wi-Fi"
        case .cellular: return String(localized: "Cellular")
        case .wired: return String(localized: "Wired")
        case .other: return String(localized: "Other")
        case .offline: return String(localized: "No connection")
        }
    }

    var systemImage: String {
        switch self {
        case .wifi: return "wifi"
        case .cellular: return "antenna.radiowaves.left.and.right"
        case .wired: return "cable.connector"
        case .other: return "network"
        case .offline: return "wifi.slash"
        }
    }

    /// For the copied snapshot, which stays in English.
    var rawName: String {
        switch self {
        case .wifi: return "wifi"
        case .cellular: return "cellular"
        case .wired: return "wired"
        case .other: return "other"
        case .offline: return "none"
        }
    }
}

/// The in-call stats sheet's content, from one `CallStats` read: the quality
/// rating, the rows, plain-language hints and the text "Copy stats" puts on
/// the pasteboard. Pure, so tests hold it.
///
/// Everything is measured on this phone from the RTP it receives. The mobile
/// media path has no RTCP, so how our audio reached the far end (loss out,
/// round trip) is shown as not measured rather than guessed, and there is no
/// jitter buffer to report.
struct CallStatsReport: Equatable {
    let stats: CallStats
    var network: CallNetworkKind?
    /// Seconds since the call was answered, from the call screen's timer.
    var duration: TimeInterval?
    /// How many mic gaps the last `MicGapHistory.window` seconds added; nil
    /// until there are two reads that far apart.
    var recentMicGaps: UInt64?
    /// How hot the phone is, read by the app itself.
    var thermalState: ProcessInfo.ThermalState = .nominal
    /// Whether Low Power Mode is on, which slows the CPU down.
    var lowPowerMode = false
    /// The core reported heavy load within the last `HeavyLoadHold.holdOn`
    /// seconds, so the busy hint does not flicker on and off between reads.
    var recentHeavyLoad = false

    /// Busy now, or busy moments ago.
    private var isBusy: Bool { stats.heavyLoad || recentHeavyLoad }

    // MARK: Thresholds

    /// Recent incoming loss, in percent, from which audio may cut out.
    static let highLossPercent = 2.0
    /// Jitter, in milliseconds, from which audio may sound choppy.
    static let highJitterMs = 30.0
    /// Silence from the far end, in milliseconds, that means audio stopped.
    static let noAudioMs: UInt64 = 3_000
    /// Packets sent per second below which we send slower than real time
    /// (50 is real time for 20 ms frames).
    static let slowSendPerSecond = 45.0
    /// New mic gaps within `MicGapHistory.window` from which the microphone
    /// is dropping out: 5 frames is 100 ms of silence sent in 5 s.
    static let micGapsDropping: UInt64 = 5

    // MARK: Quality

    var quality: CallQuality { stats.quality }

    static func label(for quality: CallQuality) -> String {
        switch quality {
        case .unknown: return String(localized: "Unknown")
        case .good: return String(localized: "Good")
        case .fair: return String(localized: "Fair")
        case .poor: return String(localized: "Poor")
        }
    }

    /// Fill for the `cellularbars` symbol.
    static func barValue(for quality: CallQuality) -> Double {
        switch quality {
        case .unknown: return 0
        case .good: return 1
        case .fair: return 0.6
        case .poor: return 0.25
        }
    }

    /// The indicator's VoiceOver label: "Call quality, Good".
    static func accessibilityLabel(for quality: CallQuality) -> String {
        String(localized: "Call quality, \(label(for: quality))")
    }

    // MARK: Hints

    /// The raw values are the stable names "Copy stats" writes.
    enum Hint: String, Equatable, CaseIterable {
        case highLoss = "high-loss"
        case unsteady = "unsteady"
        case noAudio = "no-audio"
        case slowSend = "slow-send"
        case micDropouts = "mic-dropouts"
        case busy = "busy"
        case hot = "hot"
        case lowPower = "low-power"
        case notEncrypted = "not-encrypted"

        var message: String {
            switch self {
            case .highLoss: return String(localized: "High packet loss: audio may cut out")
            case .unsteady: return String(localized: "Unsteady connection: audio may sound choppy")
            case .noAudio: return String(localized: "No audio arriving from the other side")
            case .slowSend: return String(localized: "Sending audio slower than real time")
            case .micDropouts: return String(localized: "Microphone audio is dropping out")
            case .busy: return String(localized: "Your phone is busy: audio may break up")
            case .hot: return String(localized: "Your phone is hot and may be slowing down: audio may suffer")
            case .lowPower: return String(localized: "Low Power Mode is on: it can affect call audio")
            case .notEncrypted: return String(localized: "Call is not encrypted")
            }
        }

        var systemImage: String {
            switch self {
            case .highLoss: return "waveform.badge.exclamationmark"
            case .unsteady: return "waveform.path"
            case .noAudio: return "speaker.slash"
            case .slowSend: return "speedometer"
            case .micDropouts: return "mic.badge.xmark"
            case .busy: return "cpu"
            case .hot: return "thermometer.high"
            case .lowPower: return "battery.25percent"
            case .notEncrypted: return "lock.open.fill"
            }
        }
    }

    /// The hints whose thresholds the call has crossed, most serious first.
    var hints: [Hint] {
        var hints: [Hint] = []
        if !stats.onHold, noAudioArriving { hints.append(.noAudio) }
        // On hold the core freezes loss and jitter: nothing to judge.
        if !stats.onHold, stats.recentLossPercent >= Self.highLossPercent { hints.append(.highLoss) }
        if !stats.onHold, stats.jitterMs >= Self.highJitterMs { hints.append(.unsteady) }
        if !stats.onHold, let sent = stats.sentPerSecond, sent < Self.slowSendPerSecond {
            hints.append(.slowSend)
        }
        if !stats.onHold, let recent = recentMicGaps, recent >= Self.micGapsDropping {
            hints.append(.micDropouts)
        }
        // The core's own measure: send slots woken late, so frames go out
        // bunched. Nothing is sent on hold.
        if !stats.onHold, isBusy { hints.append(.busy) }
        if isHot { hints.append(.hot) }
        if lowPowerMode { hints.append(.lowPower) }
        if !stats.encrypted { hints.append(.notEncrypted) }
        return hints
    }

    /// Serious or critical: iOS is throttling the phone to cool it down.
    private var isHot: Bool {
        thermalState == .serious || thermalState == .critical
    }

    /// Nothing from the far end for `noAudioMs`. Also when no packet has
    /// arrived at all: the core then rates the call Poor with no MOS (timed
    /// from the start of media) while `msSinceLastPacket` is still null.
    private var noAudioArriving: Bool {
        if let silent = stats.msSinceLastPacket, silent >= Self.noAudioMs { return true }
        return stats.quality == .poor && stats.mos == nil
    }

    // MARK: Rows

    enum RowID: String, CaseIterable {
        case quality, codec, encrypted, lossIn, lossOut, jitter, packetsPerSecond, micGaps, deviceLoad,
             roundTrip, network, mediaServer, duration
    }

    struct Row: Identifiable, Equatable {
        let id: RowID
        let title: String
        let value: String
        let systemImage: String
        /// Shown in amber: the row is why a hint is up.
        var isWarning = false
    }

    var rows: [Row] {
        let hints = Set(hints)
        return [
            Row(id: .quality, title: String(localized: "Quality"), value: qualityValue,
                systemImage: "cellularbars"),
            Row(id: .codec, title: String(localized: "Codec"), value: codecValue, systemImage: "waveform"),
            Row(id: .encrypted, title: String(localized: "Encrypted"),
                value: stats.encrypted ? String(localized: "Yes (SRTP)") : String(localized: "No"),
                systemImage: stats.encrypted ? "lock.fill" : "lock.open.fill",
                isWarning: !stats.encrypted),
            Row(id: .lossIn, title: String(localized: "Packet loss in"),
                value: String(localized: "\(Self.percent(stats.recentLossPercent)) recent, \(Self.percent(stats.lossPercent)) whole call"),
                systemImage: "arrow.down.circle", isWarning: hints.contains(.highLoss)),
            Row(id: .lossOut, title: String(localized: "Packet loss out"), value: Self.notMeasured,
                systemImage: "arrow.up.circle"),
            Row(id: .jitter, title: String(localized: "Jitter"), value: Self.milliseconds(stats.jitterMs),
                systemImage: "waveform.path", isWarning: hints.contains(.unsteady)),
            Row(id: .packetsPerSecond, title: String(localized: "Packets per second"), value: packetsPerSecondValue,
                systemImage: "speedometer", isWarning: hints.contains(.slowSend)),
            Row(id: .micGaps, title: String(localized: "Mic gaps"),
                value: String(localized: "\(stats.micGaps.formatted()) of \(stats.packetsSent.formatted()) frames"),
                systemImage: "mic", isWarning: hints.contains(.micDropouts)),
            Row(id: .deviceLoad, title: String(localized: "Device load"), value: deviceLoadValue,
                systemImage: "cpu", isWarning: hints.contains(.busy)),
            Row(id: .roundTrip, title: String(localized: "Round trip"),
                value: stats.rttMs.map(Self.milliseconds) ?? Self.notMeasured, systemImage: "arrow.triangle.2.circlepath"),
            Row(id: .network, title: String(localized: "Network"),
                value: network?.label ?? String(localized: "Unknown"),
                systemImage: network?.systemImage ?? "network"),
            Row(id: .mediaServer, title: String(localized: "Media server"),
                value: stats.remoteAddress.isEmpty ? "–" : stats.remoteAddress, systemImage: "server.rack"),
            Row(id: .duration, title: String(localized: "Call duration"),
                value: duration.map(CallClock.format) ?? "–", systemImage: "clock"),
        ]
    }

    private var qualityValue: String {
        let label = Self.label(for: stats.quality)
        guard let mos = stats.mos else { return label }
        return String(localized: "\(label), MOS \(mos.formatted(.number.precision(.fractionLength(1))))")
    }

    private var codecValue: String {
        let khz = (Double(stats.clockRate) / 1000).formatted(.number.precision(.fractionLength(0...1)))
        return String(localized: "\(stats.codec), \(khz) kHz")
    }

    private var packetsPerSecondValue: String {
        guard let sent = stats.sentPerSecond, let received = stats.receivedPerSecond else {
            return String(localized: "Measuring…")
        }
        return String(localized: "\(Self.whole(sent)) sent, \(Self.whole(received)) received")
    }

    private var deviceLoadValue: String {
        let load = isBusy
            ? String(localized: "Device load: Busy", defaultValue: "Busy")
            : String(localized: "Device load: Normal", defaultValue: "Normal")
        let late = stats.lateSends.formatted()
        guard let cpu = stats.cpuPercent else {
            return String(localized: "\(load), \(late) late sends, app CPU not measured")
        }
        return String(localized: "\(load), \(late) late sends, app CPU \(Self.percent(cpu, digits: 0))")
    }

    static var notMeasured: String { String(localized: "Not measured") }

    static func percent(_ value: Double, digits: Int = 1) -> String {
        (value / 100).formatted(.percent.precision(.fractionLength(digits)))
    }

    static func milliseconds(_ value: Double) -> String {
        String(localized: "\(value.formatted(.number.precision(.fractionLength(0)))) ms")
    }

    static func whole(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0)))
    }

    // MARK: Copy

    /// The snapshot "Copy stats" copies: every row with raw numbers, in
    /// English and a fixed format, so it reads the same in a support ticket
    /// whatever the phone's language.
    func copyText(at date: Date, appVersion: String) -> String {
        func number(_ value: Double?, _ digits: Int = 1) -> String {
            value.map { String(format: "%.\(digits)f", $0) } ?? "n/a"
        }
        let s = stats
        let quality: String
        switch s.quality {
        case .unknown: quality = "unknown"
        case .good: quality = "good"
        case .fair: quality = "fair"
        case .poor: quality = "poor"
        }
        var lines = [
            "Aria call stats",
            "Time: \(date.ISO8601Format())",
            "App: Aria iOS \(appVersion)",
            "Call: \(s.callId)",
            "Quality: \(quality) (MOS \(number(s.mos, 2)))",
            "Codec: \(s.codec) @ \(s.clockRate) Hz",
            "Encrypted: \(s.encrypted ? "yes (SRTP)" : "no")",
            "On hold: \(s.onHold ? "yes" : "no")",
            "Packet loss in: recent \(number(s.recentLossPercent, 2))%, whole call \(number(s.lossPercent, 2))%"
                + " (\(s.packetsLost) lost of \(s.packetsExpected) expected)",
            "Packet loss out: not measured (no RTCP)",
            "Jitter: \(number(s.jitterMs)) ms",
            "Packets per second: sent \(number(s.sentPerSecond)), received \(number(s.receivedPerSecond))",
            "Packets: sent \(s.packetsSent), received \(s.packetsReceived)",
            "Bytes: sent \(s.bytesSent), received \(s.bytesReceived)",
            "Mic gaps: \(s.micGaps) of \(s.packetsSent) frames"
                + " (\(recentMicGaps.map(String.init) ?? "n/a") in the last \(Int(MicGapHistory.window)) s)",
            "Since last packet: \(s.msSinceLastPacket.map { "\($0) ms" } ?? "n/a")",
            "Device load: \(s.heavyLoad ? "busy" : "normal") (late sends \(s.lateSends),"
                + " app CPU \(s.cpuPercent.map { "\(number($0))% of one core" } ?? "n/a"))",
            "Thermal state: \(Self.rawName(thermalState))",
            "Low Power Mode: \(lowPowerMode ? "on" : "off")",
            "Round trip: \(s.rttMs.map { "\(number($0)) ms" } ?? "not measured (no RTCP)")",
            "Network: \(network?.rawName ?? "unknown")",
            "Media server: \(s.remoteAddress) (local port \(s.localPort))",
            "Call duration: \(duration.map { "\(Int($0)) s" } ?? "n/a")",
        ]
        let hints = hints
        if !hints.isEmpty {
            lines.append("Hints: " + hints.map(\.rawValue).joined(separator: ", "))
        }
        return lines.joined(separator: "\n")
    }

    /// For the copied snapshot, which stays in English.
    static func rawName(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }
}

/// Keeps the busy hint up for a few seconds after the core last reported
/// heavy load: `heavy_load` comes from a rate over a few seconds and can
/// cross its threshold back and forth from one read to the next.
struct HeavyLoadHold {
    /// How long the hint stays after the last busy read.
    static let holdOn: TimeInterval = 5

    private var lastBusy: Date?

    /// Record one read; returns whether the phone counts as busy now.
    mutating func record(_ heavyLoad: Bool, at date: Date) -> Bool {
        if heavyLoad { lastBusy = date }
        guard let lastBusy else { return false }
        return date.timeIntervalSince(lastBusy) < Self.holdOn
    }

    mutating func reset() {
        lastBusy = nil
    }
}

/// Mic gap counts over the last few reads, so the sheet can tell gaps that
/// are happening now from ones earlier in the call.
struct MicGapHistory {
    /// How far back "recent" reaches.
    static let window: TimeInterval = 5

    private var samples: [(date: Date, gaps: UInt64)] = []

    mutating func record(_ gaps: UInt64, at date: Date) {
        // A restarted stream counts from zero again: start over.
        if let last = samples.last, gaps < last.gaps { samples.removeAll() }
        samples.append((date, gaps))
        // Keep the newest read at or before the window's start, as the base.
        while samples.count > 2, date.timeIntervalSince(samples[1].date) >= Self.window {
            samples.removeFirst()
        }
    }

    /// Gaps added over the last `window` seconds, or nil until the reads
    /// span it.
    var recent: UInt64? {
        guard let first = samples.first, let last = samples.last,
              last.date.timeIntervalSince(first.date) >= Self.window else { return nil }
        return last.gaps - first.gaps
    }

    mutating func reset() {
        samples.removeAll()
    }
}
