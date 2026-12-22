import SwiftUI

/// The full-screen call (DESIGN.md §5 Call screen): a drifting mesh, the
/// SRTP lock and call quality at the top, the caller in the middle, the
/// other call as a glass card, a 3×2 grid of glass controls, and Hang-up.
/// Incoming calls show Decline and Answer, which morph into the in-call
/// controls when answered.
struct CallView: View {
    @AppStorage(CallVideo.preference) private var videoEnabled = false
    @EnvironmentObject var callManager: CallManager
    @EnvironmentObject var sipEngine: SipEngineManager

    @Namespace private var glass
    @AccessibilityFocusState private var nameFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    @State private var showKeypad = false
    /// The call the transfer sheet is for, fixed when Transfer is tapped so
    /// the sheet never moves to a call that takes the screen meanwhile.
    @State private var transferCall: ActiveCall?
    @State private var showAddCall = false
    @State private var showMoveTo = FixtureMode.shows(.moveTo)
    /// Where the caller block (name, verification, timer, badges) ends and
    /// where the screen ends, in the window's coordinates: Move to… as a
    /// sheet takes only what lies between them, so it never covers the timer.
    @State private var callerBottom: CGFloat = 0
    @State private var screenBottom: CGFloat = 0
    /// Where the caller block starts and the top bar ends, in the same
    /// space: Move to… as a popover keeps between them, so it never covers
    /// the avatar or the name.
    @State private var callerTop: CGFloat = 0
    @State private var topBarBottom: CGFloat = 0
    /// The layout the screen is drawn in, for the Move to… popover.
    @State private var shownLayout = Layout.column
    /// The call the Hold for me sheet is for, fixed when it is tapped.
    @State private var holdForMeCall: ActiveCall?
    @ObservedObject private var holdForMe = HoldForMeModel.shared
    /// The header's name comes from the directory when the call has none of
    /// its own: a directory that arrives mid-call renames the caller.
    @ObservedObject private var directory = CompanyDirectory.shared
    @State private var isCompletingTransfer = false
    @State private var transferError: String?
    @State private var link = CallLinkStatus()
    /// Live call quality, read once a second while a call with media is on
    /// screen; the quality capsule and the stats sheet draw from it.
    @StateObject private var callStats = CallStatsMonitor()
    @State private var showStats = false
    /// The call Record was tapped for while the disclosure was unaccepted.
    @State private var disclosureFor: UUID?
    @State private var banner: BannerMessage?
    @AppStorage(CallerVerificationSetting.key) private var showVerification = false

    var body: some View {
        // The call these controls were drawn for. Buttons act on it, not on
        // whatever call is on screen when the tap lands.
        let shown = callManager.activeCall
        let screen = ZStack {
            CallBackground()
            // The controls scroll in their own glass container; glass from
            // a container outside a scroll view is drawn unclipped, so
            // scrolled content would show over Hang-up. Hang-up and the
            // answer buttons sit below in theirs: Decline morphs into
            // Hang-up, and at the largest text sizes the rest scrolls while
            // Hang-up never does.
            VStack(spacing: 0) {
                // At least the available height, so the spacers lay it out
                // when it fits; it scrolls (with a flashed indicator) when
                // it does not.
                GeometryReader { proxy in
                    ScrollView {
                        GlassEffectContainer(spacing: Space.l) {
                            content(shown, size: proxy.size)
                                .frame(minHeight: proxy.size.height)
                        }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .scrollIndicatorsFlash(onAppear: true)
                    .clipped()
                }
                GlassEffectContainer(spacing: Space.l) {
                    bottomActions(shown)
                        .padding(.top, Space.m)
                        .padding(.bottom, Space.l)
                }
            }
        }
        .environment(\.colorScheme, .dark)
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).maxY } action: { screenBottom = $0 }
        .banner($banner)
        // A refused Hold for me leaves the call as it was; say why.
        .onChange(of: holdForMe.banner) { _, refusal in
            guard let refusal else { return }
            banner = .error(String(localized: refusal.message))
            holdForMe.banner = nil
        }
        .animation(Motion.standard(reduceMotion: reduceMotion), value: shown?.state)
        .animation(Motion.standard(reduceMotion: reduceMotion), value: callManager.otherCalls.map(\.uuid))
        return withAnnouncements(withAlerts(withSheets(screen, shown: shown)), shown: shown)
    }

    private func withSheets(_ view: some View, shown: ActiveCall?) -> some View {
        view
            .sheet(isPresented: $showKeypad) {
                CallKeypadSheet { digit in
                    if let shown { callManager.sendDTMF(uuid: shown.uuid, digit) }
                    DTMFTone.play(digit)
                } onEnd: {
                    if let shown { callManager.endCall(uuid: shown.uuid) }
                }
            }
            .sheet(item: $transferCall) { call in
                TransferView(callUUID: call.uuid, callerName: call.displayName)
                    .environmentObject(callManager)
            }
            .sheet(isPresented: $showAddCall) {
                AddCallView()
                    .environmentObject(callManager)
            }
            .sheet(item: $holdForMeCall) { call in
                HoldForMeSheet(call: call)
            }
    }

    private func withAlerts(_ view: some View) -> some View {
        view
            .alert(
                "Transfer Failed",
                isPresented: Binding(get: { transferError != nil }, set: { if !$0 { transferError = nil } }),
                presenting: transferError
            ) { _ in
                Button("OK", role: .cancel) {}
            } message: { message in
                Text(message)
            }
            .alert(
                "Record this call?",
                isPresented: Binding(get: { disclosureFor != nil }, set: { if !$0 { disclosureFor = nil } })
            ) {
                Button("Cancel", role: .cancel) {}
                Button("I'll tell them — Record") {
                    RecordingsStore.shared.acceptDisclosure()
                    if let uuid = disclosureFor { startRecording(uuid) }
                }
            } message: {
                Text("In many places everyone on a call must know it is being recorded. Tell the other party before you record.")
            }
    }

    private func withAnnouncements(_ view: some View, shown: ActiveCall?) -> some View {
        view
            .task(id: shown?.callId) {
                while !Task.isCancelled {
                    refreshLink(shown)
                    try? await Task.sleep(for: .seconds(2))
                }
            }
            .task(id: shown?.uuid) { announceBack(shown) }
            // Stops when the call ends or another call takes the screen.
            .task(id: Self.statsCallId(shown)) { await callStats.run(callId: Self.statsCallId(shown)) }
            .onChange(of: Self.statsCallId(shown)) { _, callId in
                if callId == nil { showStats = false }
            }
            .onAppear { nameFocused = true }
            .onChange(of: shown?.state) { _, state in
                announce(state)
                refreshLink(shown)
            }
            // Every call-state event carries the call's encryption; a change
            // mid-call arrives with the state unchanged.
            .onChange(of: shown?.isEncrypted) { refreshLink(shown) }
            .onChange(of: shown?.isRecovering) { old, recovering in
                guard old != nil, recovering == true else { return }
                AccessibilityNotification.Announcement(String(localized: "Reconnecting…")).post()
            }
            .onChange(of: shown?.isRecording) { old, recording in
                guard old != nil, let recording else { return }
                AccessibilityNotification.Announcement(
                    recording ? String(localized: "Recording started") : String(localized: "Recording stopped")
                ).post()
            }
    }

    /// The call whose stats to read: the one on screen, once it has media
    /// (connected, or held after connecting) and until it ends.
    static func statsCallId(_ shown: ActiveCall?) -> String? {
        guard let shown, shown.isConnected, shown.state != .ended else { return nil }
        return shown.callId
    }

    /// Re-read the call's encryption, and give the one-time notice if the
    /// call is (or has just become) unencrypted.
    private func refreshLink(_ shown: ActiveCall?) {
        link = CallLinkStatus.current(call: shown)
        let notices = CallEncryptionNotices.shared
        notices.retain(only: Set(callManager.registry.calls.map(\.uuid)))
        if let shown, notices.shouldNotify(call: shown.uuid, encryption: link.encryption) {
            showUnencryptedExplanation()
        }
    }

    /// The banner (announced as it appears) explaining an unencrypted call:
    /// the one-time notice, and again when the capsule is tapped.
    private func showUnencryptedExplanation() {
        banner = .warning(CallEncryption.unencryptedExplanation)
    }

    // MARK: - Layout

    /// How the call screen arranges the caller and the controls.
    enum Layout: Equatable {
        /// An iPhone: the caller above the controls, spread down the screen.
        case column
        /// A tall regular-width window (an iPad upright): the caller and the
        /// controls kept together in the middle of the screen.
        case centred
        /// A wide, short window (an iPad on its side, or a wide Split View):
        /// the caller beside the controls.
        case sideBySide
    }

    /// The layout for a window `size` in `sizeClass`. Pure, so tests can
    /// hold it.
    static func layout(for size: CGSize, sizeClass: UserInterfaceSizeClass?) -> Layout {
        if isSideBySide(size) { return .sideBySide }
        return sizeClass == .regular ? .centred : .column
    }

    /// A wide, short window puts the caller beside the controls instead of
    /// above them.
    static func isSideBySide(_ size: CGSize) -> Bool {
        size.width >= 640 && size.width > size.height * 1.1
    }

    /// Control, avatar and gap sizes: the design sizes on an iPhone, larger
    /// at regular width so the controls are in proportion to an iPad.
    struct Metrics: Equatable {
        let controlCell: CGFloat
        let controlCircle: CGFloat
        let avatar: CGFloat
        /// Between the caller and the controls when they are kept together.
        let groupGap: CGFloat

        static let compact = Metrics(controlCell: ComponentSize.callControlCell,
                                     controlCircle: ComponentSize.callControl,
                                     avatar: ComponentSize.avatarCall, groupGap: Space.xxxl)
        static let regular = Metrics(controlCell: 120, controlCircle: 80, avatar: 128,
                                     groupGap: Space.xxxl + Space.xl)

        static func forSizeClass(_ sizeClass: UserInterfaceSizeClass?) -> Metrics {
            sizeClass == .regular ? .regular : .compact
        }
    }

    private var metrics: Metrics { .forSizeClass(horizontalSizeClass) }

    /// The widest the call's column grows on a big screen: the other-call
    /// cards and the controls keep a readable width rather than spreading
    /// across an iPad.
    private static let columnMaxWidth: CGFloat = 560

    private func content(_ shown: ActiveCall?, size: CGSize) -> some View {
        let layout = Self.layout(for: size, sizeClass: horizontalSizeClass)
        let showsControls = shown.map { phase(of: $0) != .incoming } ?? false
        let controlsWidth = min(size.width, Self.columnMaxWidth + 2 * Space.screenMargin)
        // The height here already excludes Hang Up. Give the call controls
        // and attended transfer priority over the decorative avatar.
        let compact = layout == .column && showsControls &&
            (size.height < 600 || !otherCallsShown.isEmpty || dynamicTypeSize > .xLarge)
        let gap = compact ? Space.s : Space.xl
        return VStack(spacing: 0) {
                // The chip and the overflow keep to the screen's edges.
                topBar(shown)
                    .padding(.top, Space.xs)

                VStack(spacing: Space.xs) {
                    ForEach(otherCallsShown) { other in
                        OtherCallCard(
                            call: other,
                            canSwap: canSwap(with: other),
                            canMerge: callManager.canMergeCalls,
                            onSwap: { if let shown { callManager.swapCalls(active: shown.uuid, held: other.uuid) } },
                            onMerge: { callManager.mergeCalls() },
                            onEnd: { callManager.endCall(uuid: other.uuid) }
                        )
                        .transition(.move(edge: .top).combined(with: .opacity))
                    }
                }
                .frame(maxWidth: Self.columnMaxWidth)
                .padding(.top, Space.s)

                Spacer(minLength: gap)

                switch layout {
                case .sideBySide:
                    HStack(alignment: .center, spacing: Space.xxxl) {
                        callerHeader(shown)
                            .frame(maxWidth: .infinity)
                        if let shown, showsControls {
                            VStack(spacing: 0) {
                                controlsAndTransfer(shown, width: controlsWidth)
                            }
                            .frame(maxWidth: Self.columnMaxWidth)
                        }
                    }
                    .frame(maxWidth: 1100)
                    Spacer(minLength: Space.m)
                case .centred:
                    // Caller and controls as one group, in the middle: the
                    // spacers above and below share the free height.
                    VStack(spacing: metrics.groupGap) {
                        callerHeader(shown)
                        if let shown, showsControls {
                            VStack(spacing: 0) {
                                controlsAndTransfer(shown, width: controlsWidth)
                            }
                        }
                    }
                    .frame(maxWidth: Self.columnMaxWidth)
                    Spacer(minLength: gap)
                case .column:
                    callerHeader(shown, compact: compact)

                    Spacer(minLength: gap)

                    if let shown, showsControls {
                        controlsAndTransfer(shown, width: controlsWidth)
                        Spacer(minLength: compact ? Space.xxs : Space.m)
                    }
                }
            }
            .padding(.horizontal, Space.screenMargin)
            .frame(maxWidth: .infinity)
            .onChange(of: layout, initial: true) { _, layout in shownLayout = layout }
    }

    @ViewBuilder
    private func controlsAndTransfer(_ shown: ActiveCall, width: CGFloat) -> some View {
        controls(shown, width: width)
        if let pair = callManager.attendedTransferPair, !callManager.isInConference {
            completeTransferButton(pair)
                .accessibilityIdentifier("call.completeTransfer")
                .padding(.top, Space.m)
        }
    }

    // MARK: Top bar

    private func topBar(_ shown: ActiveCall?) -> some View {
        HStack(spacing: Space.xs) {
            if shown?.isConnected == true, link.encryption != .unknown {
                if link.encryption == .unencrypted {
                    Button(action: showUnencryptedExplanation) {
                        // A 44 pt target around the slimmer capsule.
                        linkChip
                            .frame(minHeight: ComponentSize.iconButton)
                            .contentShape(.rect)
                    }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text(linkAccessibilityText))
                        .accessibilityHint(Text("Explains why this call isn't encrypted"))
                        .accessibilityIdentifier("call.notEncrypted")
                } else {
                    linkChip
                        .accessibilityIdentifier(link.encryption == .encrypted ? "call.encrypted" : "call.link")
                }
            }
            if Self.statsCallId(shown) != nil {
                qualityIndicator(shown)
            }
            Spacer(minLength: 0)
            if let shown, shown.isConnected {
                moreMenu(shown)
            }
        }
        .frame(minHeight: ComponentSize.iconButton)
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).maxY } action: { topBarBottom = $0 }
    }

    /// The top row's glass, tinted with the mesh's primary so the chip and
    /// the overflow match wherever the gradient has drifted.
    static let topBarGlass = Glass.regular.tint(AriaColor.callMesh[1].opacity(0.55))

    /// The quality capsule beside the lock: it opens the live stats, as a
    /// popover from the capsule at regular width and a sheet on an iPhone.
    private func qualityIndicator(_ shown: ActiveCall?) -> some View {
        CallQualityIndicator(quality: callStats.stats?.quality ?? .unknown) { showStats = true }
            .popover(isPresented: $showStats, arrowEdge: .top) {
                CallStatsSheet(monitor: callStats, call: shown)
            }
    }

    /// One glass capsule: the SRTP lock. A call that is not encrypted gets a
    /// solid amber capsule with an open lock instead, never the look of an
    /// encrypted one, for as long as it lasts.
    private var linkChip: some View {
        let unencrypted = link.encryption == .unencrypted
        return HStack(spacing: Space.s) {
            switch link.encryption {
            case .encrypted:
                Label("Encrypted", systemImage: "lock.fill")
            case .unencrypted:
                Label {
                    Text("Not encrypted")
                } icon: {
                    Image(systemName: "lock.open.fill")
                        .foregroundStyle(AriaColor.warning)
                }
            case .unknown:
                EmptyView()
            }
        }
        .labelStyle(CompactLabelStyle())
        .ariaFont(.label)
        .lineLimit(1)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .foregroundStyle(unencrypted ? AriaColor.onWarningContainer : .white)
        .padding(.horizontal, Space.s)
        .frame(minHeight: ComponentSize.iconButton - Space.xs)
        .background {
            // Solid, not glass: the label keeps its contrast wherever the
            // gradient behind it has drifted.
            if unencrypted {
                Capsule().fill(AriaColor.warningContainer)
            }
        }
        .glassEffect(unencrypted ? .identity : Self.topBarGlass, in: .capsule)
        .contentShape(.capsule)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(linkAccessibilityText))
    }

    private var linkAccessibilityText: String {
        var parts: [String] = []
        switch link.encryption {
        case .encrypted: parts.append(String(localized: "Encrypted call"))
        case .unencrypted: parts.append(String(localized: "Call not encrypted"))
        case .unknown: break
        }
        return parts.joined(separator: ", ")
    }

    /// The overflow: Record and Merge/Split.
    private func moreMenu(_ shown: ActiveCall) -> some View {
        Menu {
            if shown.isRecording {
                Button("Stop Recording", systemImage: "stop.circle") {
                    callManager.stopRecording(uuid: shown.uuid)
                }
            } else {
                Button("Record", systemImage: "record.circle") { startRecording(shown.uuid) }
            }
            if shown.lineID == nil {
                Button("Move to…", systemImage: "arrow.left.arrow.right") { showMoveTo = true }
                    .accessibilityIdentifier("call.moveTo")
            }
            if holdForMe.canHoldForMe(shown) {
                Button(String(localized: "Hold for me"), systemImage: "hourglass") { holdForMeCall = shown }
                    .accessibilityIdentifier("call.holdForMe")
            }
            if callManager.isInConference {
                Button("Split Calls", systemImage: "arrow.triangle.branch") { callManager.splitConference() }
                    .accessibilityIdentifier("call.split")
            } else if callManager.canMergeCalls {
                Button("Merge Calls", systemImage: "arrow.triangle.merge") { callManager.mergeCalls() }
                    .accessibilityIdentifier("call.merge")
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.body.weight(.semibold))
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .foregroundStyle(.white)
                .frame(width: ComponentSize.iconButton, height: ComponentSize.iconButton)
                .glassEffect(Self.topBarGlass.interactive(), in: .circle)
        }
        .accessibilityLabel(Text("More call actions"))
        .accessibilityIdentifier("call.more")
        // A popover from the overflow at regular width, sized to stay clear
        // of the caller and the timer upright on an iPad; a sheet below the
        // caller on an iPhone.
        .popover(isPresented: $showMoveTo, arrowEdge: .top) {
            MoveToView(sheetHeight: moveToSheetHeight,
                       popoverHeight: Self.moveToPopoverHeight(layout: shownLayout, callerTop: callerTop,
                                                               topBarBottom: topBarBottom))
        }
    }

    /// The room a popover's arrow and its gap take under the button.
    static let popoverArrowAllowance: CGFloat = Space.l

    /// The Move to… popover's height. Upright on an iPad the caller sits
    /// under the top bar, so the popover (below the overflow) takes only the
    /// room between the top bar and the caller, its list scrolling when that
    /// is short, and never covers the avatar or a long name; never shorter
    /// than the title and a row. The full height with the caller beside the
    /// controls, or until both edges are measured.
    static func moveToPopoverHeight(layout: Layout, callerTop: CGFloat, topBarBottom: CGFloat) -> CGFloat {
        guard layout == .centred, topBarBottom > 0, callerTop > topBarBottom else { return MoveToView.popoverHeight }
        let room = callerTop - topBarBottom - popoverArrowAllowance - Space.s
        return min(MoveToView.popoverHeight, max(MoveToView.minimumPopoverHeight, room))
    }

    /// The height left under the caller block for the Move to… sheet, or nil
    /// until both edges are measured.
    private var moveToSheetHeight: CGFloat? {
        guard callerBottom > 0, screenBottom > callerBottom else { return nil }
        return screenBottom - callerBottom - Space.s
    }

    // MARK: Caller

    private func callerHeader(_ shown: ActiveCall?, compact: Bool = false) -> some View {
        VStack(spacing: compact ? Space.xs : Space.s) {
            // Left out at accessibility sizes, leaving room for the controls.
            if let shown, videoEnabled, shown.videoEligible, let id = shown.callId, callManager.otherCalls.isEmpty {
                CallVideoTile(callId: id, hangUp: { callManager.endCall(uuid: shown.uuid) })
                    .id(shown.uuid)
            } else if !isLargeText && (!compact || otherCallsShown.isEmpty) {
                CallerAvatar(uri: callManager.isInConference || shown?.lineID != nil ? "" : (shown?.callbackURI ?? ""),
                             name: callManager.isInConference ? headerName(shown) : (shown?.avatarName ?? ""),
                             size: compact ? ComponentSize.rowWithAvatar : metrics.avatar, onGlass: true)
                    .id(callManager.isInConference ? nil : shown?.uuid)
                    .glassEffectID("avatar", in: glass)
                    .padding(.bottom, Space.xxs)
            }

            Text(headerName(shown))
                .ariaFont(.headline)
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .minimumScaleFactor(0.7)
                .dynamicTypeSize(...DynamicTypeSize.accessibility2)
                .accessibilityAddTraits(.isHeader)
                .accessibilityFocused($nameFocused)
                .accessibilityIdentifier("call.name")

            if let label = shown?.lineLabel {
                (shown?.direction == .outbound ? Text("From \(label)") : Text("On \(label)"))
                    .ariaFont(.label)
                    .foregroundStyle(.white.opacity(0.85))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .accessibilityIdentifier("call.line")
            }

            if let subtitle = headerSubtitle(shown) {
                Text(subtitle)
                    .ariaFont(.bodySmall)
                    .foregroundStyle(.white.opacity(0.75))
                    .lineLimit(1)
            }

            if let badge = CallerVerificationSetting.badge(for: shown?.callerVerification, enabled: showVerification) {
                CallerVerificationLabel(badge: badge)
                    .foregroundStyle(.white.opacity(0.85))
            }

            statusLine(shown)
                .padding(.top, Space.xxs)

            if shown?.isRecording == true {
                RecordingBadge()
                    .transition(.scale.combined(with: .opacity))
            }
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
            callerTop = frame.minY
            callerBottom = frame.maxY
        }
        // A container, so its texts keep their own elements; the layout
        // tests find the caller block by it.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("call.caller")
    }

    @ViewBuilder
    private func statusLine(_ shown: ActiveCall?) -> some View {
        if let shown {
            switch phase(of: shown) {
            case .active:
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    Text(CallClock.format(shown.duration))
                        .ariaFont(.display)
                        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                        .monospacedDigit()
                        .foregroundStyle(.white)
                        .contentTransition(reduceMotion ? .identity : .numericText())
                        .accessibilityLabel(Text("Call time"))
                        .accessibilityIdentifier("call.timer")
                        .accessibilityValue(Text(Duration.seconds(Int(shown.duration))
                            .formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide))))
                }
                if shown.isRecovering {
                    // The core beeps meanwhile and chirps when audio is back.
                    Label("Reconnecting…", systemImage: "wifi.exclamationmark")
                        .ariaFont(.label)
                        .foregroundStyle(.white.opacity(0.85))
                        .accessibilityIdentifier("call.reconnecting")
                } else if let began = shown.originalStartedAt {
                    Text("Started \(began.formatted(date: .omitted, time: .shortened))")
                        .ariaFont(.label)
                        .foregroundStyle(.white.opacity(0.7))
                        .accessibilityIdentifier("call.movedStart")
                }
            case .held:
                statusText(String(localized: "On hold"), systemImage: "pause.fill")
            case .incoming where shown.originate != nil:
                statusText(OriginateLabel.answerPrompt, systemImage: "antenna.radiowaves.left.and.right", ringing: true)
            case .incoming where shown.holdReturnId != nil:
                holdReturnStatus(shown)
            case .incoming where shown.isReturning:
                statusText(ReturningCallLabel.status, systemImage: "arrow.uturn.backward", ringing: true)
                    .accessibilityIdentifier("call.comingBack")
            case .incoming:
                statusText(String(localized: "Incoming call"), systemImage: "antenna.radiowaves.left.and.right",
                           ringing: true)
            case .connecting:
                statusText(shown.connectingStatus, systemImage: "antenna.radiowaves.left.and.right", ringing: true)
            }
        }
    }

    /// Why a hold-return call is ringing, from its wait when known.
    private func holdReturnRing(_ shown: ActiveCall) -> HoldReturnRing {
        HoldReturnRing(wait: shown.holdReturnId.flatMap { holdForMe.waits[$0] })
    }

    /// The far party of a Hold for me wait is back. After the maximum wait
    /// the ring says so instead and asks what to do; Rejoin now rings like
    /// any incoming call.
    @ViewBuilder
    private func holdReturnStatus(_ shown: ActiveCall) -> some View {
        let ring = holdReturnRing(shown)
        let systemImage = ring == .theyreBack || ring == .rejoin ? "antenna.radiowaves.left.and.right" : "hourglass"
        statusText(ring.status(name: shown.holdReturnLabelName), systemImage: systemImage, ringing: true)
        if ring.showsTapToRejoin {
            Text("Tap to rejoin")
                .ariaFont(.label)
                .foregroundStyle(.white.opacity(0.7))
        }
    }

    private func statusText(_ text: String, systemImage: String, ringing: Bool = false) -> some View {
        HStack(spacing: Space.xs) {
            Image(systemName: systemImage)
                .symbolEffect(.variableColor.iterative, isActive: ringing && !reduceMotion)
                .accessibilityHidden(true)
            Text(text)
        }
        .font(AriaTextStyle.title.font)
        .foregroundStyle(.white.opacity(0.85))
        .multilineTextAlignment(.center)
        // Capped so a long word ("Eingehender") never breaks mid-word.
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .frame(minHeight: AriaTextStyle.display.lineHeight)
    }

    private func headerName(_ shown: ActiveCall?) -> String {
        if callManager.isInConference { return String(localized: "Conference") }
        return shown?.shownName ?? ""
    }

    private func headerSubtitle(_ shown: ActiveCall?) -> String? {
        if callManager.isInConference {
            return callManager.registry.conference.map(\.displayName).formatted(.list(type: .and))
        }
        guard let shown else { return nil }
        if let party = shown.displayParty {
            let number = party.formattedNumber
            return number == shown.shownName ? nil : number
        }
        return shown.shownName == shown.remoteUri ? nil : DialFormatter.format(shown.remoteUri)
    }

    // MARK: Controls

    private var isLargeText: Bool { dynamicTypeSize.isAccessibilitySize }

    /// Three 96 pt cells (120 pt at regular width); at accessibility sizes two columns that share the
    /// width, so the larger labels fit without shrinking.
    private var controlColumns: [GridItem] {
        isLargeText
            ? Array(repeating: GridItem(.flexible(), spacing: Space.m), count: 2)
            : Array(repeating: GridItem(.fixed(metrics.controlCell), spacing: Space.l), count: 3)
    }

    private var controlCellWidth: CGFloat? { isLargeText ? nil : metrics.controlCell }

    /// The control labels, for fitting the pills.
    private func controlLabels(_ shown: ActiveCall) -> [String] {
        [String(localized: "Mute"), String(localized: "Keypad"), String(localized: "Speaker"),
         String(localized: "Hold"), String(localized: "Add call"), String(localized: "Transfer")]
    }

    private func controls(_ shown: ActiveCall, width: CGFloat) -> some View {
        let connected = shown.isConnected
        let columnWidth = (width - 2 * Space.screenMargin - Space.m) / 2
        let cap = PillLabelFit.cap(labels: controlLabels(shown), columnWidth: columnWidth,
                                   current: dynamicTypeSize)
        return LazyVGrid(columns: controlColumns, spacing: isLargeText ? Space.m : Space.l) {
            CallControlButton(icon: shown.isMuted ? "mic.slash.fill" : "mic.fill",
                              label: String(localized: "Mute"), isActive: shown.isMuted,
                              glassID: "answer", namespace: glass, cellWidth: controlCellWidth, circleSize: metrics.controlCircle, isPill: isLargeText, labelSizeCap: cap) {
                callManager.setMuted(uuid: shown.uuid, !shown.isMuted)
            }
            CallControlButton(icon: "circle.grid.3x3.fill", label: String(localized: "Keypad"),
                              isActive: showKeypad, isToggle: false, glassID: "keypad", namespace: glass, cellWidth: controlCellWidth, circleSize: metrics.controlCircle, isPill: isLargeText, labelSizeCap: cap) {
                showKeypad = true
            }
            .accessibilityIdentifier("call.keypad")
            CallControlButton(icon: callManager.isSpeakerOn ? "speaker.wave.3.fill" : "speaker.wave.2.fill",
                              label: String(localized: "Speaker"), isActive: callManager.isSpeakerOn,
                              glassID: "speaker", namespace: glass, cellWidth: controlCellWidth, circleSize: metrics.controlCircle, isPill: isLargeText, labelSizeCap: cap) {
                callManager.setSpeaker(!callManager.isSpeakerOn)
            }
            CallControlButton(icon: "pause.fill", label: String(localized: "Hold"), isActive: shown.isOnHold,
                              glassID: "hold", namespace: glass, cellWidth: controlCellWidth, circleSize: metrics.controlCircle, isPill: isLargeText, labelSizeCap: cap) {
                callManager.setHeld(uuid: shown.uuid, !shown.isOnHold)
            }
            .disabled(!connected)
            CallControlButton(icon: "plus", label: String(localized: "Add call"), isToggle: false,
                              glassID: "add", namespace: glass, cellWidth: controlCellWidth, circleSize: metrics.controlCircle, isPill: isLargeText, labelSizeCap: cap) {
                showAddCall = true
            }
            .disabled(!connected || !callManager.canAddCall)
            CallControlButton(icon: "phone.arrow.right", label: String(localized: "Transfer"), isToggle: false,
                              glassID: "transfer", namespace: glass, cellWidth: controlCellWidth, circleSize: metrics.controlCircle, isPill: isLargeText, labelSizeCap: cap) {
                transferCall = shown
            }
            .accessibilityIdentifier("call.transfer")
            .disabled(shown.callId == nil)
        }
        .transition(.opacity.combined(with: .scale(scale: 0.92)))
    }

    /// Join the transferred call's party to the consulted party and drop out
    /// of both calls.
    private func completeTransferButton(_ pair: (transferred: ActiveCall, consult: ActiveCall)) -> some View {
        AriaButton(isCompletingTransfer ? "Transferring…" : "Complete Transfer",
                   systemImage: "phone.arrow.right", kind: .standard, isLoading: isCompletingTransfer) {
            isCompletingTransfer = true
            callManager.completeAttendedTransfer(
                transferred: pair.transferred.uuid,
                consult: pair.consult.uuid
            ) { error in
                isCompletingTransfer = false
                transferError = error?.localizedDescription
            }
        }
        .foregroundStyle(.white)
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .accessibilityHint(Text("Connects \(pair.transferred.displayName) to \(pair.consult.displayName) and ends both of your calls."))
    }

    // MARK: Bottom

    private func bottomActions(_ shown: ActiveCall?) -> some View {
        VStack(spacing: Space.m) {
            if let shown { holdReturnExtras(shown) }
            answerOrHangUp(shown)
        }
    }

    /// A hold-return ring shows what the far party said and Still on hold;
    /// once answered, Still on hold stays for the PBX's ten seconds.
    @ViewBuilder
    private func holdReturnExtras(_ shown: ActiveCall) -> some View {
        if let id = shown.holdReturnId {
            let showsStillOnHold = holdReturnRing(shown).showsStillOnHold
            if phase(of: shown) == .incoming {
                let lines = holdForMe.transcripts[id] ?? []
                if !lines.isEmpty {
                    // The call's column width on a big screen, not a band
                    // across the whole window.
                    HoldReturnTranscript(lines: lines)
                        .frame(maxWidth: Self.columnMaxWidth + 2 * Space.screenMargin)
                }
                if showsStillOnHold { stillOnHoldButton(shown, waitId: id, endsCall: true) }
            } else if showsStillOnHold, let joinedAt = shown.joinedAt {
                // Re-drawn at the boundary, so the button goes on time.
                TimelineView(.explicit([joinedAt, joinedAt.addingTimeInterval(HoldReturnRules.stillOnHoldWindow)])) { _ in
                    if HoldReturnRules.showsStillOnHold(joinedAt: joinedAt, now: Date()) {
                        stillOnHoldButton(shown, waitId: id, endsCall: false)
                    }
                }
            }
        }
    }

    /// "Still on hold": the person is not there. Ringing, the local ring
    /// then ends too (the PBX goes back to waiting). A refusal or a second
    /// tap while one is in flight changes nothing.
    private func stillOnHoldButton(_ shown: ActiveCall, waitId: String, endsCall: Bool) -> some View {
        AriaButton("Still on hold", systemImage: "hourglass", kind: .standard) {
            Task {
                guard await holdForMe.stillOnHold(waitId) else { return }
                if endsCall { callManager.endCall(uuid: shown.uuid) }
            }
        }
        .foregroundStyle(.white)
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .accessibilityIdentifier("call.stillOnHold")
    }

    @ViewBuilder
    private func answerOrHangUp(_ shown: ActiveCall?) -> some View {
        if let shown, phase(of: shown) == .incoming {
            if callManager.otherCalls.isEmpty {
                if videoEnabled && shown.offersVideo {
                    Button {
                        callManager.answerCall(uuid: shown.uuid, video: true)
                    } label: {
                        Label("Answer with video", systemImage: "video.fill")
                            .padding(.horizontal, 10)
                    }
                    .buttonStyle(.glass)
                    .tint(.white)
                    .accessibilityHint("You can preview your camera before choosing to share.")
                    .accessibilityIdentifier("call.answerVideo")
                }
                HStack(spacing: Space.xxxl + Space.xl) {
                    CallActionButton(role: .hangUp, accessibilityLabel: String(localized: "Decline"),
                                     caption: String(localized: "Decline"), glassID: "hangup", namespace: glass) {
                        callManager.endCall(uuid: shown.uuid)
                    }
                    CallActionButton(role: .answer, accessibilityLabel: videoEnabled && shown.offersVideo ? String(localized: "Answer with audio") : String(localized: "Answer"),
                                     caption: videoEnabled && shown.offersVideo ? String(localized: "Audio") : String(localized: "Answer"), glassID: "answer", namespace: glass) {
                        callManager.answerCall(uuid: shown.uuid)
                    }
                }
            } else {
                // Call waiting: say what happens to the call in progress.
                HStack(alignment: .top, spacing: Space.s) {
                    CallActionButton(role: .hangUp, accessibilityLabel: String(localized: "Decline"),
                                     caption: String(localized: "Decline"), glassID: "hangup", namespace: glass) {
                        callManager.endCall(uuid: shown.uuid)
                    }
                    CallActionButton(role: .hangUp, accessibilityLabel: String(localized: "End and answer"),
                                     caption: String(localized: "End & Answer"), icon: "phone.arrow.down.left.fill") {
                        callManager.answerCall(uuid: shown.uuid, .endOthers)
                    }
                    .accessibilityIdentifier("call.endAndAnswer")
                    CallActionButton(role: .answer, accessibilityLabel: String(localized: "Hold and answer"),
                                     caption: String(localized: "Hold & Answer"), glassID: "answer", namespace: glass) {
                        callManager.answerCall(uuid: shown.uuid, .holdOthers)
                    }
                    .accessibilityIdentifier("call.holdAndAnswer")
                }
            }
        } else {
            CallActionButton(role: .hangUp, accessibilityLabel: String(localized: "End call"),
                             glassID: "hangup", namespace: glass) {
                if let shown { callManager.endCall(uuid: shown.uuid) }
            }
            .accessibilityIdentifier("call.hangUp")
        }
    }

    // MARK: - State

    enum Phase: Equatable { case incoming, connecting, active, held }

    private func phase(of call: ActiveCall) -> Phase {
        switch call.state {
        case .incoming: return .incoming
        case .connecting, .ended: return .connecting
        case .connected: return call.isOnHold ? .held : .active
        case .onHold: return .held
        }
    }

    /// The other calls, unless they are in the conference the header shows.
    private var otherCallsShown: [ActiveCall] {
        callManager.isInConference ? callManager.otherCalls.filter { !$0.inConference } : callManager.otherCalls
    }

    /// Swap is offered from the talking call on screen to a held one.
    private func canSwap(with other: ActiveCall) -> Bool {
        guard let current = callManager.activeCall else { return false }
        return callManager.registry.canSwap(active: current.uuid, held: other.uuid)
    }

    private func startRecording(_ uuid: UUID) {
        do {
            try callManager.startRecording(uuid: uuid)
        } catch RecordingError.disclosureRequired {
            disclosureFor = uuid
        } catch {
            banner = .error(error.localizedDescription)
        }
    }

    /// A hold-return ring is announced to VoiceOver by name: "They're back"
    /// only when a person is (or may be) there.
    private func announceBack(_ shown: ActiveCall?) {
        guard let shown, shown.holdReturnId != nil, phase(of: shown) == .incoming else { return }
        let text = holdReturnRing(shown).announcement(name: shown.holdReturnLabelName)
        AccessibilityNotification.Announcement(text).post()
    }

    private func announce(_ state: ActiveCall.ActiveCallState?) {
        let text: String
        switch state {
        case .connected: text = String(localized: "Call connected")
        case .onHold: text = String(localized: "Call on hold")
        case .ended: text = String(localized: "Call ended")
        default: return
        }
        AccessibilityNotification.Announcement(text).post()
    }
}
