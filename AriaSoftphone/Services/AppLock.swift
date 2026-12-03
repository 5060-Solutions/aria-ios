import Combine
import Foundation
import LocalAuthentication
import SwiftUI
import UIKit

// App lock: Face ID, Touch ID or the device passcode before the app's
// content is shown. Off by default, like the desktop's (aria #120, #127).
//
// The lock covers the whole app, so the recordings, transcripts, voicemail
// and its transcriptions, message threads and their previews are all behind
// it. A call does not lift it: while locked, the cover stays up whatever the
// call state (a ringing call included, so anyone who rings the phone sees
// nothing of the app), and the call gets its own screen above the cover (the
// in-app call screen with mute, keypad, hold, hang up and transfer, and no
// way out of it into history, contacts, recordings, messages or Settings).
// CallKit's system UI handles answer and decline. The idle relock is held off
// while a call is up. What the lock cannot reach: the text of a message
// notification (the notification service owns that; the user can hide
// previews in iOS Settings) and the CallKit incoming-call screen, which shows
// the caller.

// MARK: - The OS prompt, behind a protocol

enum AppLockMethod: Equatable {
    case faceID, touchID, opticID
    /// Only the device passcode.
    case passcode
}

enum AppLockAvailability: Equatable {
    case available(AppLockMethod)
    /// No passcode is set on this device, so there is nothing to check
    /// against.
    case unavailable
}

enum AppLockAuthResult: Equatable {
    case success
    /// The user dismissed the prompt, or it could not be shown now.
    case canceled
    /// The check ran and did not pass.
    case failed
    /// The device can no longer authenticate (the passcode was removed).
    case unavailable
}

/// The platform's check that the person holding the phone is its owner. The
/// app uses `LocalAuthenticator`; tests use a fake.
protocol UserAuthenticating {
    func availability() -> AppLockAvailability
    func authenticate(reason: String) async -> AppLockAuthResult
}

/// `LocalAuthentication` with the device-owner policy: biometrics, with the
/// passcode as the fallback the system offers itself.
struct LocalAuthenticator: UserAuthenticating {
    func availability() -> AppLockAvailability {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else { return .unavailable }
        var biometricError: NSError?
        if context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &biometricError) {
            switch context.biometryType {
            case .faceID: return .available(.faceID)
            case .touchID: return .available(.touchID)
            case .opticID: return .available(.opticID)
            default: break
            }
        }
        return .available(.passcode)
    }

    func authenticate(reason: String) async -> AppLockAuthResult {
        let context = LAContext()
        do {
            let passed = try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            return passed ? .success : .failed
        } catch let error as LAError {
            // The policy falls back to the passcode, so a biometry error
            // (a lockout, Face ID briefly unavailable) with a passcode set is
            // transient: never a reason to turn the lock off for good.
            let passcodeSet = LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil)
            return Self.result(for: error.code, passcodeSet: passcodeSet)
        } catch {
            return .failed
        }
    }

    /// What an `LAError` means for the lock. `unavailable` (which switches
    /// the lock off) only when there is no passcode left to check against.
    static func result(for code: LAError.Code, passcodeSet: Bool) -> AppLockAuthResult {
        switch code {
        case .passcodeNotSet:
            return .unavailable
        case .biometryNotAvailable, .biometryNotEnrolled, .biometryLockout:
            return passcodeSet ? .failed : .unavailable
        case .userCancel, .systemCancel, .appCancel:
            return .canceled
        default:
            return .failed
        }
    }
}

// MARK: - Policy

/// How long the app may be away or idle before it locks.
enum AppLockTimeout: Int, CaseIterable, Identifiable {
    case immediately = 0
    case oneMinute = 60
    case fiveMinutes = 300
    case fifteenMinutes = 900

    static let `default` = AppLockTimeout.oneMinute

    var id: Int { rawValue }
    var seconds: TimeInterval { TimeInterval(rawValue) }

    var title: LocalizedStringKey {
        switch self {
        case .immediately: return "Immediately"
        case .oneMinute: return "After 1 minute"
        case .fiveMinutes: return "After 5 minutes"
        case .fifteenMinutes: return "After 15 minutes"
        }
    }
}

/// What the window above the app shows.
enum AppLockSurface: Equatable {
    /// Nothing: the app is usable.
    case none
    /// The lock screen.
    case cover
    /// The in-app call screen, with nothing else reachable from it.
    case call
}

/// The lock's decisions, free of UIKit so tests table them.
enum AppLockPolicy {
    /// What sits above the app. A call never lifts the cover: with one up,
    /// the call's own screen is shown instead, and only that.
    static func surface(enabled: Bool, locked: Bool, shielded: Bool, hasCall: Bool) -> AppLockSurface {
        guard enabled, locked || shielded else { return .none }
        return hasCall ? .call : .cover
    }

    /// Whether coming back to the app, or an idle check, should lock it.
    /// `away` is how long since the last interaction or since it left the
    /// screen. Never while a call exists.
    static func shouldLock(enabled: Bool, away: TimeInterval, timeout: AppLockTimeout, hasCall: Bool) -> Bool {
        guard enabled, !hasCall else { return false }
        return away >= timeout.seconds
    }

    /// Whether an idle foreground app locks: "Immediately" means on leaving
    /// the app, not while the person is using it.
    static func shouldLockWhileIdle(enabled: Bool, idle: TimeInterval, timeout: AppLockTimeout, hasCall: Bool) -> Bool {
        timeout != .immediately && shouldLock(enabled: enabled, away: idle, timeout: timeout, hasCall: hasCall)
    }
}

// MARK: - Controller

@MainActor
final class AppLockController: ObservableObject {
    static let shared = AppLockController(
        authenticator: LocalAuthenticator(),
        defaults: .standard,
        hasCall: { !CallManager.shared.registry.isEmpty }
    )

    static let enabledKey = "appLockEnabled"
    static let timeoutKey = "appLockTimeout"

    /// Whether the app's content is hidden until the owner checks in.
    @Published private(set) var isLocked: Bool
    /// The privacy cover shown while the app is not active, so the app
    /// switcher's snapshot and a Control Center pull show no content. Not a
    /// lock: coming back inside the timeout lifts it without a prompt.
    @Published private(set) var isShielded = false
    @Published private(set) var isAuthenticating = false
    @Published private(set) var isEnabled: Bool
    @Published private(set) var timeout: AppLockTimeout

    private let authenticator: UserAuthenticating
    private let defaults: UserDefaults
    private let now: () -> Date
    private let hasCall: () -> Bool
    private var lastActive: Date
    private var callWasUp = false

    init(
        authenticator: UserAuthenticating,
        defaults: UserDefaults,
        now: @escaping () -> Date = Date.init,
        hasCall: @escaping () -> Bool
    ) {
        self.authenticator = authenticator
        self.defaults = defaults
        self.now = now
        self.hasCall = hasCall
        let enabled = defaults.bool(forKey: Self.enabledKey)
        isEnabled = enabled
        // A cold launch starts locked.
        isLocked = enabled
        timeout = defaults.object(forKey: Self.timeoutKey) == nil
            ? .default
            : (AppLockTimeout(rawValue: defaults.integer(forKey: Self.timeoutKey)) ?? .default)
        lastActive = now()
    }

    var availability: AppLockAvailability { authenticator.availability() }

    /// What is above the app right now.
    var surface: AppLockSurface {
        AppLockPolicy.surface(enabled: isEnabled, locked: isLocked, shielded: isShielded, hasCall: hasCall())
    }

    /// Whether anything is above the app right now.
    var covers: Bool { surface != .none }

    // MARK: Setting it up

    /// Turn the lock on, after the owner has passed one check, so a lock
    /// cannot be switched on by someone who cannot pass it. Returns whether
    /// it is on.
    func enable(reason: String) async -> Bool {
        guard case .available = authenticator.availability() else { return false }
        guard await authenticator.authenticate(reason: reason) == .success else { return false }
        isEnabled = true
        isLocked = false
        lastActive = now()
        defaults.set(true, forKey: Self.enabledKey)
        return true
    }

    /// Turn the lock off, after the owner passes the same check that turns it
    /// on: a lock that anyone holding the unlocked phone can switch off is no
    /// lock. With no passcode left there is nothing to check against, so it
    /// goes off. Returns whether it is off.
    func disable(reason: String) async -> Bool {
        guard isEnabled else { return true }
        switch await authenticator.authenticate(reason: reason) {
        case .success, .unavailable:
            disableWithoutCheck()
            return true
        case .canceled, .failed:
            return false
        }
    }

    /// Off with no check: signing out (nothing is left to protect) and a
    /// device whose passcode was removed.
    func disableWithoutCheck() {
        isEnabled = false
        isLocked = false
        isShielded = false
        defaults.set(false, forKey: Self.enabledKey)
    }

    func setTimeout(_ value: AppLockTimeout) {
        timeout = value
        defaults.set(value.rawValue, forKey: Self.timeoutKey)
    }

    // MARK: Following the app

    func scenePhaseChanged(_ phase: ScenePhase) {
        guard isEnabled else { return }
        switch phase {
        case .active:
            isShielded = false
            if AppLockPolicy.shouldLock(enabled: isEnabled, away: now().timeIntervalSince(lastActive),
                                        timeout: timeout, hasCall: hasCall()) {
                isLocked = true
            }
            if covers && isLocked { Task { await unlock() } }
        case .inactive:
            // Visible, so the clock keeps running from the last touch.
            isShielded = true
        case .background:
            isShielded = true
            // The time away counts from the moment it left the screen.
            if !hasCall() { lastActive = now() }
            if timeout == .immediately && !hasCall() { isLocked = true }
        @unknown default:
            break
        }
    }

    /// A touch, or anything else that shows the person is there.
    func noteActivity() {
        guard isEnabled, !isLocked else { return }
        lastActive = now()
    }

    /// The idle check, run on a timer while the app is in front.
    func tick() {
        let call = hasCall()
        if callWasUp && !call { lastActive = now() }
        callWasUp = call
        guard isEnabled, !isLocked else { return }
        if AppLockPolicy.shouldLockWhileIdle(enabled: isEnabled, idle: now().timeIntervalSince(lastActive),
                                             timeout: timeout, hasCall: call) {
            isLocked = true
        }
    }

    // MARK: Unlocking

    func unlock() async {
        guard isEnabled, isLocked, !isAuthenticating else { return }
        isAuthenticating = true
        defer { isAuthenticating = false }
        let reason = String(localized: "Unlock Aria to see your recordings, messages and voicemail.")
        switch await authenticator.authenticate(reason: reason) {
        case .success:
            isLocked = false
            lastActive = now()
        case .unavailable:
            // The passcode was removed: there is nothing left to check, and
            // keeping the lock would lock the owner out for good.
            AppLog.shared.log("lock", "App lock turned off: the device has no passcode")
            disableWithoutCheck()
        case .canceled, .failed:
            break
        }
    }
}

// MARK: - The cover

/// What the lock shows: the mark, one line and the button that asks again.
struct AppLockCoverView: View {
    @ObservedObject var controller: AppLockController

    var body: some View {
        ZStack {
            AriaColor.background.ignoresSafeArea()
            if controller.isLocked {
                VStack(spacing: Space.l) {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 44, weight: .regular))
                        .foregroundStyle(AriaColor.primary)
                        .accessibilityHidden(true)
                    Text("Aria Is Locked")
                        .ariaFont(.headline)
                        .foregroundStyle(AriaColor.onSurface)
                    Text("Calls still ring and can be answered.")
                        .ariaFont(.body)
                        .foregroundStyle(AriaColor.onSurfaceVariant)
                        .multilineTextAlignment(.center)
                    AriaButton("Unlock", systemImage: "faceid", kind: .prominent, size: .primary) {
                        Task { await controller.unlock() }
                    }
                    .accessibilityIdentifier("applock.unlock")
                }
                .padding(Space.screenMargin)
            }
        }
        .accessibilityIdentifier("applock.cover")
    }
}

/// The call screen above the lock: the same call screen the app shows, with
/// the pickers that read the address book left out. It sits in the lock's own
/// window, so nothing under it (the tabs, Settings, a sheet that was open when
/// the app locked) can be reached from it.
struct LockedCallSurface: View {
    @ObservedObject private var calls = CallManager.shared
    @ObservedObject private var engine = SipEngineManager.shared

    var body: some View {
        ZStack {
            AriaColor.background.ignoresSafeArea()
            if calls.activeCall != nil {
                CallView()
                    .environmentObject(calls)
                    .environmentObject(engine)
                    .environment(\.onLockedSurface, true)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("call.screen")
            }
        }
        .accessibilityIdentifier("applock.call")
    }
}

/// Whether a view is on the call screen above the lock.
private struct OnLockedSurfaceKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var onLockedSurface: Bool {
        get { self[OnLockedSurfaceKey.self] }
        set { self[OnLockedSurfaceKey.self] = newValue }
    }
}

/// Puts the cover in a window of its own above everything, sheets and alerts
/// included: a SwiftUI overlay would sit under a Settings sheet that was open
/// when the app locked. With a call up the window shows the call screen
/// instead of the lock screen.
@MainActor
final class AppLockWindowPresenter {
    private var window: UIWindow?
    private var shown: AppLockSurface = .none

    func update(controller: AppLockController) {
        let surface = controller.surface
        if surface == .none {
            window?.isHidden = true
            shown = .none
        } else {
            show(controller, surface: surface)
        }
    }

    private func show(_ controller: AppLockController, surface: AppLockSurface) {
        if window != nil, shown != surface {
            window?.rootViewController = Self.host(for: surface, controller: controller)
        }
        shown = surface
        if window == nil {
            guard let scene = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState != .unattached }) else { return }
            let window = UIWindow(windowScene: scene)
            window.windowLevel = .alert + 1
            window.rootViewController = Self.host(for: surface, controller: controller)
            self.window = window
        }
        window?.isHidden = false
    }

    private static func host(for surface: AppLockSurface, controller: AppLockController) -> UIViewController {
        let host: UIViewController
        if surface == .call {
            host = UIHostingController(rootView: LockedCallSurface())
        } else {
            host = UIHostingController(rootView: AppLockCoverView(controller: controller))
        }
        host.view.backgroundColor = .clear
        return host
    }
}

/// Installs the lock on the app's root view.
struct AppLockHost: ViewModifier {
    @ObservedObject var controller: AppLockController = .shared
    @ObservedObject private var calls = CallManager.shared
    @Environment(\.scenePhase) private var scenePhase
    @State private var presenter = AppLockWindowPresenter()
    private let idleTimer = Timer.publish(every: 15, on: .main, in: .common).autoconnect()

    func body(content: Content) -> some View {
        content
            // A touch anywhere is activity, without taking it from the view.
            .simultaneousGesture(DragGesture(minimumDistance: 0).onChanged { _ in controller.noteActivity() },
                                 including: controller.isEnabled ? .all : .none)
            .onChange(of: scenePhase, initial: true) { _, phase in
                controller.scenePhaseChanged(phase)
                presenter.update(controller: controller)
            }
            .onChange(of: controller.isLocked) { _, locked in
                presenter.update(controller: controller)
                if locked && scenePhase == .active { Task { await controller.unlock() } }
            }
            .onChange(of: controller.isShielded) { _, _ in presenter.update(controller: controller) }
            .onChange(of: controller.isEnabled) { _, _ in presenter.update(controller: controller) }
            .onChange(of: calls.registry.isEmpty) { _, _ in presenter.update(controller: controller) }
            .onChange(of: calls.activeCall?.uuid) { _, _ in presenter.update(controller: controller) }
            .onReceive(idleTimer) { _ in
                controller.tick()
                presenter.update(controller: controller)
            }
    }
}
