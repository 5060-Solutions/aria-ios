import AriaKit
import SwiftUI
import Combine
import PushKit
import UserNotifications

@main
struct AriaSoftphoneApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var callManager = CallManager.shared
    @StateObject private var sipEngine = SipEngineManager.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(callManager)
                .environmentObject(sipEngine)
                .modifier(DeepLinkHandling())
                .modifier(CallNotices())
                .modifier(CallMoveOverlays())
                .modifier(AppLockHost())
                .onChange(of: scenePhase) { _, phase in
                    // Foreground or background for Bluetooth follows the scene,
                    // not "resign active", which the permission alert, Control
                    // Center, the notification shade and banners also cause.
                    guard !FixtureMode.isActive else { return }
                    switch phase {
                    case .background: Proximity.shared.enteredBackground()
                    case .inactive, .active: Proximity.shared.enteredForeground()
                    @unknown default: break
                    }
                }
        }
    }
}

/// UIKit App Delegate for push notification registration and lifecycle.
class AppDelegate: NSObject, UIApplicationDelegate {
    let pushRegistry = PKPushRegistry(queue: DispatchQueue.main)

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        #if DEBUG
        // UI tests and screenshots: canned data, no engine, no network, no
        // push registration, no permission prompts.
        if let scene = FixtureMode.scene {
            MainActor.assumeIsolated { FixtureBootstrap.apply(scene: scene) }
            return true
        }
        #endif

        // Migrate any secrets left in UserDefaults by older builds into the
        // Keychain, then scrub them. Runs once; a no-op thereafter.
        KeychainStore.migrateLegacyDefaultsIfNeeded()
        SetupLinkService.repairHostedApi()

        // Initialize the Rust runtime
        initRuntime()

        // Apple Watch setup: WatchConnectivity, for the Settings switch and
        // the watch's answers. Not in fixture mode (returned above).
        MainActor.assumeIsolated {
            WatchConnectedReporter.shared.attach(to: WatchPairingController.shared)
            WatchPairingController.shared.activate()
            // The watch's Recents say what History says about each call.
            WatchPairingController.shared.followHistory(CallHistoryStore.shared)
        }

        // Rebuild the SIP engine from the stored account. Without this the
        // engine existed only after an interactive login, so a relaunched app
        // could neither place calls nor fetch an incoming call's offer.
        PhoneLines.shared.restore()
        SipEngineManager.shared.restoreSessionInBackground()

        // Phones set up by hand with no SIP server stored the tenant domain,
        // which has no DNS records, so they never registered. Ask the PBX for
        // the server once and register again. Quiet; retried next launch.
        MainActor.assumeIsolated { SipServerRepair.runOncePerLaunch() }

        // Tell the core about every network change (Wi-Fi <-> cellular, a
        // new address, the network coming back) so it re-checks its gateway
        // connection at once instead of on its next heartbeat.
        SipEngineManager.shared.startNetworkMonitoring()

        // Register for VoIP pushes. PushKit is the incoming-call path
        // whatever the state of the gateway connection or the network
        // monitor: the delegate is set here, synchronously, so a push that
        // cold-launched the app is delivered and reported to CallKit before
        // any engine restore finishes.
        pushRegistry.delegate = PushHandler.shared
        pushRegistry.desiredPushTypes = [.voIP]

        // Local notifications (missed calls) are shown in the foreground
        // too. Permission is asked for after sign-in, not here.
        UNUserNotificationCenter.current().delegate = self
        LocalNotifications.registerCategories()

        // The regular APNs token, for text-message alerts (PushKit above stays
        // the call path). Needs no permission: whether an alert shows is the
        // notification authorization, asked for after sign-in.
        application.registerForRemoteNotifications()

        // Bluetooth proximity, only if the person turned it on: follow
        // whether a call is up, and pick the scan back up when the system
        // relaunched the app for it. Nothing here asks for permission.
        MainActor.assumeIsolated {
            Proximity.shared.observeCalls(CallManager.shared.$registry.map { !$0.isEmpty }.eraseToAnyPublisher())
            Proximity.shared.launched()
        }

        return true
    }

    func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        SipEngineManager.shared.updateAlertToken(ApnsToken.hex(deviceToken))
    }

    func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: Error
    ) {
        AppLog.shared.log("app", "APNs alert registration failed: \(error)")
    }

    func applicationDidBecomeActive(_ application: UIApplication) {
        guard !FixtureMode.isActive else { return }
        // A launch-time restore can fail while the device is locked or
        // offline, and a backgrounded app's gateway connection may have gone
        // stale; coming to the foreground is the natural retry. The restore
        // is a no-op once the engine is registered.
        PhoneLines.shared.restore()
        SipEngineManager.shared.reconnect()
        // A launch before first unlock could not read the password for it.
        MainActor.assumeIsolated { SipServerRepair.runOncePerLaunch() }
        // Voicemail (and the badge), server history, DND and forwarding:
        // now, then every minute while active.
        MainActor.assumeIsolated {
            ActivityRefresher.shared.becameActive()
            MessagingService.shared.becameActive()
            CallMoveModel.shared.becameActive()
            // History and the recordings index kept in memory while the key
            // was unavailable (before first unlock) are written now.
            CallHistoryStore.shared.flushPending()
            RecordingsStore.shared.flushPending()
            // The flag from /me, and the waits the PBX still has open: one
            // may have ended while the app was away.
            Task { await HoldForMeModel.shared.becameActive() }
            Task { await Proximity.shared.becameActive() }
            Task { await WatchConnectedReporter.shared.becameActive() }
            // The company directory: a 304 when nothing changed.
            Task { await CompanyDirectory.shared.refresh() }
            // A watch removal the PBX could not complete earlier.
            WatchPairingController.shared.removals.retryAll()
            // Set up a watch waiting for it (automatic setup).
            WatchPairingController.shared.becameActive()
            // App Store version and the minimum from app-versions.json, at most once a day.
            Task { await StoreUpdates.shared.becameActive() }
        }
    }

    func applicationProtectedDataDidBecomeAvailable(_ application: UIApplication) {
        guard !FixtureMode.isActive else { return }
        PhoneLines.shared.restore()
        SipEngineManager.shared.reconnect()
    }

    func applicationWillResignActive(_ application: UIApplication) {
        guard !FixtureMode.isActive else { return }
        MainActor.assumeIsolated {
            ActivityRefresher.shared.resignedActive()
            MessagingService.shared.resignedActive()
            CallMoveModel.shared.resignedActive()
            Proximity.shared.resignedActive()
            WatchConnectedReporter.shared.resignedActive()
        }
    }

    func applicationWillTerminate(_ application: UIApplication) {
        guard !FixtureMode.isActive else { return }
        shutdownRuntime()
    }
}

extension AppDelegate: UNUserNotificationCenterDelegate {
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let payload = notification.request.content.userInfo
        if payload["lineId"] != nil && PhoneLines.shared.snapshot.recipient(payload)?.primary != true {
            completionHandler([])
            return
        }
        completionHandler([.banner, .list, .sound])
    }

    /// A tap on a text-message notification opens its thread.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let userInfo = response.notification.request.content.userInfo
        if userInfo["lineId"] != nil && PhoneLines.shared.snapshot.recipient(userInfo)?.primary != true {
            completionHandler()
            return
        }
        if let parsed = HoldWaitNotification.parse(userInfo: userInfo) {
            let hold = HoldWaitNotice(event: parsed.event, remoteNumber: parsed.remoteNumber, remoteName: parsed.remoteName)
            let action = response.actionIdentifier
            Task { @MainActor in
                if action == LocalNotifications.callAgainAction {
                    HoldForMeModel.shared.callAgain(hold.remoteNumber)
                } else if action == UNNotificationDefaultActionIdentifier {
                    HoldForMeModel.shared.showNotice(hold)
                }
            }
            completionHandler()
            return
        }
        let tenantId = UserDefaults.standard.string(forKey: AccountSettings.Key.tenantId) ?? ""
        if let target = SmsNotificationTarget.parse(userInfo, tenantId: tenantId) {
            Task { @MainActor in await MessagingService.shared.openFromNotification(target) }
        }
        completionHandler()
    }
}
