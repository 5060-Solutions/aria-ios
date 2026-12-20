import XCTest
@testable import AriaSoftphone

final class CallStatsReportTests: XCTestCase {

    /// A healthy call as the core reports it; tests change one field at a
    /// time.
    private func stats(
        encrypted: Bool = true,
        onHold: Bool = false,
        lossPercent: Double = 0.4,
        recentLossPercent: Double = 0.2,
        jitterMs: Double = 8,
        sentPerSecond: Double? = 50,
        receivedPerSecond: Double? = 49.6,
        msSinceLastPacket: UInt64? = 20,
        rttMs: Double? = nil,
        lateSends: UInt64 = 0,
        cpuPercent: Double? = 12.4,
        heavyLoad: Bool = false,
        mos: Double? = 4.32,
        quality: CallQuality = .good
    ) -> CallStats {
        CallStats(
            callId: "call-1", codec: "PCMU", clockRate: 8_000, encrypted: encrypted, onHold: onHold,
            packetsSent: 3_000, packetsReceived: 2_990, bytesSent: 516_000, bytesReceived: 514_280,
            packetsExpected: 3_002, packetsLost: 12, lossPercent: lossPercent,
            recentLossPercent: recentLossPercent, jitterMs: jitterMs,
            sentPerSecond: sentPerSecond, receivedPerSecond: receivedPerSecond,
            micGaps: 4, msSinceLastPacket: msSinceLastPacket,
            rttMs: rttMs, remoteAddress: "203.0.113.20:31044", localPort: 40_002,
            mos: mos, quality: quality,
            lateSends: lateSends, cpuPercent: cpuPercent, heavyLoad: heavyLoad
        )
    }

    // MARK: Quality

    func testEveryQualityHasALabelAndBars() {
        for quality in [CallQuality.unknown, .good, .fair, .poor] {
            XCTAssertFalse(CallStatsReport.label(for: quality).isEmpty)
            XCTAssert((0...1).contains(CallStatsReport.barValue(for: quality)))
            XCTAssertTrue(CallStatsReport.accessibilityLabel(for: quality).contains(CallStatsReport.label(for: quality)))
        }
        XCTAssertGreaterThan(CallStatsReport.barValue(for: .good), CallStatsReport.barValue(for: .fair))
        XCTAssertGreaterThan(CallStatsReport.barValue(for: .fair), CallStatsReport.barValue(for: .poor))
        XCTAssertGreaterThan(CallStatsReport.barValue(for: .poor), CallStatsReport.barValue(for: .unknown))
    }

    // MARK: Hints

    func testHealthyCallHasNoHints() {
        XCTAssertEqual(CallStatsReport(stats: stats()).hints, [])
    }

    func testHighRecentLoss() {
        XCTAssertEqual(CallStatsReport(stats: stats(recentLossPercent: 1.9)).hints, [])
        XCTAssertEqual(CallStatsReport(stats: stats(recentLossPercent: 2)).hints, [.highLoss])
        // Whole-call loss alone does not raise it: the hint is about now.
        XCTAssertEqual(CallStatsReport(stats: stats(lossPercent: 9, recentLossPercent: 0)).hints, [])
    }

    func testUnsteadyConnection() {
        XCTAssertEqual(CallStatsReport(stats: stats(jitterMs: 29.9)).hints, [])
        XCTAssertEqual(CallStatsReport(stats: stats(jitterMs: 30)).hints, [.unsteady])
    }

    func testNoAudioArrivingUnlessOnHold() {
        XCTAssertEqual(CallStatsReport(stats: stats(msSinceLastPacket: 2_999)).hints, [])
        XCTAssertEqual(CallStatsReport(stats: stats(msSinceLastPacket: 3_000)).hints, [.noAudio])
        XCTAssertEqual(CallStatsReport(stats: stats(onHold: true, msSinceLastPacket: 60_000)).hints, [])
        XCTAssertEqual(CallStatsReport(stats: stats(msSinceLastPacket: nil)).hints, [])
    }

    /// No packet has ever arrived: the core says Poor with no MOS while
    /// msSinceLastPacket is still null.
    func testNoAudioWhenNothingEverArrived() {
        let silent = stats(msSinceLastPacket: nil, mos: nil, quality: .poor)
        XCTAssertEqual(CallStatsReport(stats: silent).hints, [.noAudio])
        // Poor from loss has a MOS: not "no audio".
        XCTAssertEqual(CallStatsReport(stats: stats(msSinceLastPacket: nil, mos: 2.1, quality: .poor)).hints, [])
        XCTAssertEqual(CallStatsReport(stats: stats(onHold: true, msSinceLastPacket: nil, mos: nil, quality: .poor)).hints, [])
    }

    /// The core freezes loss and jitter on hold: no loss or jitter hints.
    func testHoldRaisesNoLossOrJitterHints() {
        let held = stats(onHold: true, recentLossPercent: 8, jitterMs: 90, sentPerSecond: 0, msSinceLastPacket: 30_000)
        XCTAssertEqual(CallStatsReport(stats: held).hints, [])
        XCTAssertEqual(CallStatsReport(stats: stats(encrypted: false, onHold: true)).hints, [.notEncrypted])
    }

    func testHintsHaveStableDistinctNames() {
        let names = CallStatsReport.Hint.allCases.map(\.rawValue)
        XCTAssertEqual(names, ["high-loss", "unsteady", "no-audio", "slow-send", "mic-dropouts", "busy", "hot",
                               "low-power", "not-encrypted"])
    }

    func testSendingSlowerThanRealTime() {
        XCTAssertEqual(CallStatsReport(stats: stats(sentPerSecond: 45)).hints, [])
        XCTAssertEqual(CallStatsReport(stats: stats(sentPerSecond: 44.9)).hints, [.slowSend])
        // Not measured yet: no hint.
        XCTAssertEqual(CallStatsReport(stats: stats(sentPerSecond: nil)).hints, [])
    }

    func testNotEncrypted() {
        XCTAssertEqual(CallStatsReport(stats: stats(encrypted: false)).hints, [.notEncrypted])
    }

    func testHintsComeMostSeriousFirst() {
        let report = CallStatsReport(stats: stats(encrypted: false, recentLossPercent: 5, jitterMs: 40,
                                                  sentPerSecond: 40, msSinceLastPacket: 5_000))
        var all = CallStatsReport(stats: stats(encrypted: false, recentLossPercent: 5, jitterMs: 40,
                                               sentPerSecond: 40, msSinceLastPacket: 5_000, heavyLoad: true))
        all.recentMicGaps = 10
        all.thermalState = .critical
        all.lowPowerMode = true
        XCTAssertEqual(all.hints, [.noAudio, .highLoss, .unsteady, .slowSend, .micDropouts, .busy, .hot, .lowPower,
                                   .notEncrypted])
        XCTAssertEqual(report.hints, [.noAudio, .highLoss, .unsteady, .slowSend, .notEncrypted])
        for hint in CallStatsReport.Hint.allCases {
            XCTAssertFalse(hint.message.isEmpty)
        }
    }

    func testMicDropoutsOnlyWhenGapsAreRecent() {
        var report = CallStatsReport(stats: stats())
        XCTAssertEqual(report.hints, [], "unknown yet")
        report.recentMicGaps = 4
        XCTAssertEqual(report.hints, [])
        report.recentMicGaps = 5
        XCTAssertEqual(report.hints, [.micDropouts])
        XCTAssertTrue(report.rows.first { $0.id == .micGaps }?.isWarning ?? false)
        var held = CallStatsReport(stats: stats(onHold: true))
        held.recentMicGaps = 50
        XCTAssertEqual(held.hints, [], "nothing to send on hold")
    }

    // MARK: Device load

    func testBusyPhoneUnlessOnHold() {
        XCTAssertEqual(CallStatsReport(stats: stats(lateSends: 40)).hints, [], "late slots earlier in the call")
        XCTAssertEqual(CallStatsReport(stats: stats(lateSends: 40, heavyLoad: true)).hints, [.busy])
        XCTAssertEqual(CallStatsReport(stats: stats(onHold: true, heavyLoad: true)).hints, [], "nothing sent on hold")
    }

    func testHotPhone() {
        var report = CallStatsReport(stats: stats())
        for state in [ProcessInfo.ThermalState.nominal, .fair] {
            report.thermalState = state
            XCTAssertEqual(report.hints, [], "\(state.rawValue)")
        }
        for state in [ProcessInfo.ThermalState.serious, .critical] {
            report.thermalState = state
            XCTAssertEqual(report.hints, [.hot], "\(state.rawValue)")
        }
    }

    func testLowPowerMode() {
        var report = CallStatsReport(stats: stats())
        report.lowPowerMode = true
        XCTAssertEqual(report.hints, [.lowPower])
    }

    /// Heat and Low Power Mode are the phone's own state, not the core's
    /// rating: they never change the quality the indicator shows.
    func testDeviceConditionsLeaveTheQualityAlone() {
        var report = CallStatsReport(stats: stats(heavyLoad: true, quality: .good))
        report.thermalState = .critical
        report.lowPowerMode = true
        XCTAssertEqual(report.quality, .good)
        XCTAssertEqual(report.rows.first { $0.id == .quality }?.value,
                       CallStatsReport(stats: stats()).rows.first { $0.id == .quality }?.value)
    }

    func testDeviceLoadRow() {
        let busy = CallStatsReport(stats: stats(lateSends: 1_234, cpuPercent: 37.6, heavyLoad: true)).rows
            .first { $0.id == .deviceLoad }
        let busyLabel = String(localized: "Device load: Busy", defaultValue: "Busy")
        let percent = CallStatsReport.percent(37.6, digits: 0)
        XCTAssertEqual(busy?.value,
                       String(localized: "\(busyLabel), \(UInt64(1_234).formatted()) late sends, app CPU \(percent)"))
        XCTAssertTrue(busy?.isWarning ?? false)

        let normal = CallStatsReport(stats: stats(lateSends: 0, cpuPercent: nil)).rows.first { $0.id == .deviceLoad }
        let normalLabel = String(localized: "Device load: Normal", defaultValue: "Normal")
        XCTAssertEqual(normal?.value,
                       String(localized: "\(normalLabel), \(UInt64(0).formatted()) late sends, app CPU not measured"))
        XCTAssertFalse(normal?.isWarning ?? true)
    }

    func testBusyHintHoldsOnForFiveSecondsAfterTheLastHeavyRead() {
        var hold = HeavyLoadHold()
        let start = Date(timeIntervalSince1970: 0)
        XCTAssertFalse(hold.record(false, at: start))
        XCTAssertTrue(hold.record(true, at: start.addingTimeInterval(1)))
        // The core's flag drops between reads: the hint stays up.
        XCTAssertTrue(hold.record(false, at: start.addingTimeInterval(2)))
        XCTAssertTrue(hold.record(false, at: start.addingTimeInterval(5.9)))
        XCTAssertFalse(hold.record(false, at: start.addingTimeInterval(6)))
        // Busy again restarts the hold; reset clears it.
        XCTAssertTrue(hold.record(true, at: start.addingTimeInterval(7)))
        hold.reset()
        XCTAssertFalse(hold.record(false, at: start.addingTimeInterval(8)))
    }

    func testRecentHeavyLoadKeepsTheBusyHintAndRow() {
        var report = CallStatsReport(stats: stats(lateSends: 40, heavyLoad: false))
        XCTAssertEqual(report.hints, [])
        report.recentHeavyLoad = true
        XCTAssertEqual(report.hints, [.busy])
        XCTAssertTrue(report.rows.first { $0.id == .deviceLoad }?.isWarning ?? false)
        let held = CallStatsReport(stats: stats(onHold: true), recentHeavyLoad: true)
        XCTAssertEqual(held.hints, [], "nothing sent on hold")
    }

    func testMicGapHistoryCountsOnlyTheLastFiveSeconds() {
        var history = MicGapHistory()
        let start = Date(timeIntervalSince1970: 0)
        // 200 gaps early in the call, then none.
        history.record(0, at: start)
        XCTAssertNil(history.recent)
        history.record(200, at: start.addingTimeInterval(1))
        for second in 2...4 { history.record(200, at: start.addingTimeInterval(Double(second))) }
        XCTAssertNil(history.recent, "less than five seconds of reads")
        history.record(200, at: start.addingTimeInterval(5))
        XCTAssertEqual(history.recent, 200)
        for second in 6...12 { history.record(200, at: start.addingTimeInterval(Double(second))) }
        XCTAssertEqual(history.recent, 0, "the early gaps have aged out")
        history.record(207, at: start.addingTimeInterval(13))
        XCTAssertEqual(history.recent, 7)
        // A restarted count starts over.
        history.record(1, at: start.addingTimeInterval(14))
        XCTAssertNil(history.recent)
    }

    func testMicGapsRowComparesWithFramesSent() {
        let row = CallStatsReport(stats: stats()).rows.first { $0.id == .micGaps }
        XCTAssertEqual(row?.value, String(localized: "\(UInt64(4).formatted()) of \(UInt64(3_000).formatted()) frames"))
    }

    // MARK: Rows

    func testRowsInOrder() {
        let report = CallStatsReport(stats: stats(), network: .wifi, duration: 125)
        XCTAssertEqual(report.rows.map(\.id), CallStatsReport.RowID.allCases)
    }

    func testIncomingLossGivesEachTimeRangeItsOwnLine() throws {
        let rows = CallStatsReport(stats: stats(lossPercent: 0.4, recentLossPercent: 12.1)).rows
        let value = try XCTUnwrap(rows.first { $0.id == .lossIn }?.value)
        let lines = value.components(separatedBy: "\n")
        XCTAssertEqual(lines.count, 2)
        XCTAssertTrue(lines.first?.contains(CallStatsReport.percent(12.1)) == true)
        XCTAssertTrue(lines.last?.contains(CallStatsReport.percent(0.4)) == true)
    }

    func testNothingIsFakedThatIsNotMeasured() {
        let rows = CallStatsReport(stats: stats(rttMs: nil)).rows
        XCTAssertEqual(rows.first { $0.id == .lossOut }?.value, CallStatsReport.notMeasured)
        XCTAssertEqual(rows.first { $0.id == .roundTrip }?.value, CallStatsReport.notMeasured)
        XCTAssertFalse(rows.contains { $0.title.localizedCaseInsensitiveContains("buffer") })
    }

    func testRoundTripShownOnceTheCoreMeasuresIt() {
        let rows = CallStatsReport(stats: stats(rttMs: 84.4)).rows
        XCTAssertEqual(rows.first { $0.id == .roundTrip }?.value, CallStatsReport.milliseconds(84.4))
    }

    func testPacketsPerSecondWaitForASecondRead() {
        let measuring = CallStatsReport(stats: stats(sentPerSecond: nil, receivedPerSecond: nil)).rows
        XCTAssertEqual(measuring.first { $0.id == .packetsPerSecond }?.value, String(localized: "Measuring…"))
    }

    func testRowsTheHintsPointAtAreMarked() {
        let rows = CallStatsReport(stats: stats(encrypted: false, recentLossPercent: 3, jitterMs: 31,
                                                sentPerSecond: 30)).rows
        let warned = Set(rows.filter(\.isWarning).map(\.id))
        XCTAssertEqual(warned, [.encrypted, .lossIn, .jitter, .packetsPerSecond])
        XCTAssertTrue(CallStatsReport(stats: stats()).rows.allSatisfy { !$0.isWarning })
    }

    func testDurationAndServerRows() {
        let rows = CallStatsReport(stats: stats(), network: .cellular, duration: 3_723).rows
        XCTAssertEqual(rows.first { $0.id == .duration }?.value, "1:02:03")
        XCTAssertEqual(rows.first { $0.id == .mediaServer }?.value, "203.0.113.20:31044")
        XCTAssertEqual(rows.first { $0.id == .network }?.value, CallNetworkKind.cellular.label)
    }

    // MARK: Network

    func testNetworkKind() {
        XCTAssertEqual(CallNetworkKind(isSatisfied: true, wifi: true, cellular: true, wired: false), .wifi)
        XCTAssertEqual(CallNetworkKind(isSatisfied: true, wifi: false, cellular: true, wired: false), .cellular)
        XCTAssertEqual(CallNetworkKind(isSatisfied: true, wifi: false, cellular: false, wired: true), .wired)
        XCTAssertEqual(CallNetworkKind(isSatisfied: true, wifi: false, cellular: false, wired: false), .other)
        XCTAssertEqual(CallNetworkKind(isSatisfied: false, wifi: true, cellular: false, wired: false), .offline)
        XCTAssertEqual(CallNetworkKind.wifi.label, "Wi-Fi")
        let kinds: [CallNetworkKind] = [.wifi, .cellular, .wired, .other, .offline]
        XCTAssertEqual(Set(kinds.map(\.systemImage)).count, kinds.count, "each kind has its own symbol")
        let rows = CallStatsReport(stats: stats(), network: .cellular).rows
        XCTAssertEqual(rows.first { $0.id == .network }?.systemImage, "antenna.radiowaves.left.and.right")
    }

    // MARK: Copy

    func testCopyTextHasEveryRowWithRawNumbers() {
        let report = CallStatsReport(stats: stats(recentLossPercent: 2.5), network: .wifi, duration: 125,
                                     recentMicGaps: nil)
        let date = Date(timeIntervalSince1970: 1_797_000_000)
        let text = report.copyText(at: date, appVersion: "1.1.2 (7)")
        for expected in [
            "Time: \(date.ISO8601Format())",
            "App: Aria iOS 1.1.2 (7)",
            "Call: call-1",
            "Quality: good (MOS 4.32)",
            "Codec: PCMU @ 8000 Hz",
            "Encrypted: yes (SRTP)",
            "Packet loss in: recent 2.50%, whole call 0.40% (12 lost of 3002 expected)",
            "Packet loss out: not measured (no RTCP)",
            "Jitter: 8.0 ms",
            "Packets per second: sent 50.0, received 49.6",
            "Mic gaps: 4 of 3000 frames (n/a in the last 5 s)",
            "Round trip: not measured (no RTCP)",
            "Network: wifi",
            "Media server: 203.0.113.20:31044 (local port 40002)",
            "Call duration: 125 s",
            "Device load: normal (late sends 0, app CPU 12.4% of one core)",
            "Thermal state: nominal",
            "Low Power Mode: off",
            "Hints: high-loss",
        ] {
            XCTAssertTrue(text.contains(expected), "missing \(expected) in:\n\(text)")
        }
    }

    func testCopyTextHasTheDeviceConditions() {
        var report = CallStatsReport(stats: stats(lateSends: 87, cpuPercent: 64.3, heavyLoad: true))
        report.thermalState = .serious
        report.lowPowerMode = true
        let text = report.copyText(at: Date(), appVersion: "1.0")
        XCTAssertTrue(text.contains("Device load: busy (late sends 87, app CPU 64.3% of one core)"), text)
        XCTAssertTrue(text.contains("Thermal state: serious"), text)
        XCTAssertTrue(text.contains("Low Power Mode: on"), text)
        XCTAssertTrue(text.contains("Hints: busy, hot, low-power"), text)
    }

    func testCopyTextWithNothingMeasuredYet() {
        let report = CallStatsReport(stats: stats(sentPerSecond: nil, receivedPerSecond: nil,
                                                  msSinceLastPacket: nil, cpuPercent: nil, mos: nil,
                                                  quality: .unknown))
        let text = report.copyText(at: Date(), appVersion: "1.0")
        XCTAssertTrue(text.contains("Quality: unknown (MOS n/a)"), text)
        XCTAssertTrue(text.contains("Packets per second: sent n/a, received n/a"), text)
        XCTAssertTrue(text.contains("Network: unknown"), text)
        XCTAssertTrue(text.contains("Call duration: n/a"), text)
        XCTAssertTrue(text.contains("Device load: normal (late sends 0, app CPU n/a)"), text)
        XCTAssertFalse(text.contains("Hints:"), text)
    }

    // MARK: Polling

    @MainActor
    func testStatsArePolledOnlyForACallWithMedia() {
        XCTAssertNil(CallView.statsCallId(nil))
        var call = ActiveCall(uuid: UUID(), callToken: nil, remoteUri: "1001", remoteName: nil,
                              direction: .outbound, state: .connecting)
        call.callId = "call-1"
        XCTAssertNil(CallView.statsCallId(call), "ringing: no media yet")
        call.state = .connected
        call.connectedAt = Date()
        XCTAssertEqual(CallView.statsCallId(call), "call-1")
        call.setHeld(true)
        XCTAssertEqual(CallView.statsCallId(call), "call-1", "held calls keep their stats")
        call.state = .ended
        XCTAssertNil(CallView.statsCallId(call), "polling stops when the call ends")
    }
}
