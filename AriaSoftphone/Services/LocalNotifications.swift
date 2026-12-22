import Foundation
import UserNotifications

/// Local notifications for what iOS does not announce for a VoIP app: a call
/// missed while the app was in the background. CallKit puts the call in the
/// Phone app's Recents but posts no "Missed call" alert of its own.
///
/// Permission is asked for once, after the first successful sign-in, when
/// there is something to notify about, rather than at first launch.
enum LocalNotifications {
    static let missedCallCategory = "MISSED_CALL"
    /// The alert push for a Hold for me wait that ended without the user
    /// rejoining (the push's `aps.category`). Registered always; it does
    /// nothing unless a PBX that supports Hold for me sends such a push.
    static let holdWaitCategory = "HOLD_WAIT"
    static let callAgainAction = "CALL_AGAIN"

    /// The notification categories with actions. "Call again" opens the app
    /// (CallKit needs it in the foreground to place the call).
    static func categories() -> Set<UNNotificationCategory> {
        let callAgain = UNNotificationAction(
            identifier: callAgainAction, title: String(localized: "Call again"), options: [.foreground]
        )
        return [UNNotificationCategory(
            identifier: holdWaitCategory, actions: [callAgain], intentIdentifiers: [], options: []
        )]
    }

    static func registerCategories(center: UNUserNotificationCenter = .current()) {
        center.setNotificationCategories(categories())
    }

    /// Ask for alert, sound and badge permission if it has never been asked.
    static func requestAuthorizationIfNeeded(center: UNUserNotificationCenter = .current()) {
        // Fixture mode never asks for anything.
        if FixtureMode.isActive { return }
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .notDetermined else { return }
            center.requestAuthorization(options: [.alert, .sound, .badge]) { _, error in
                if let error = error {
                    AppLog.shared.log("app", "Notification authorization failed: \(error)")
                }
            }
        }
    }

    /// The content of a missed-call alert; `onAnotherCall` for a ring turned
    /// away as busy while the user was on a call.
    static func missedCallContent(
        remoteUri: String, remoteName: String?, onAnotherCall: Bool = false, lineLabel: String? = nil
    ) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = onAnotherCall ? String(localized: "Missed while on another call") : String(localized: "Missed call")
        if let lineLabel { content.subtitle = String(localized: "On \(lineLabel)") }
        content.body = IncomingCaller(remoteUri, name: remoteName).missedDescription
        content.sound = .default
        content.categoryIdentifier = missedCallCategory
        content.threadIdentifier = missedCallCategory
        content.userInfo = ["remoteUri": remoteUri]
        return content
    }

    /// Post a missed-call alert. Dropped silently when the user has not
    /// allowed notifications.
    static func postMissedCall(
        remoteUri: String, remoteName: String?, onAnotherCall: Bool = false,
        lineLabel: String? = nil, center: UNUserNotificationCenter = .current()
    ) {
        let request = UNNotificationRequest(
            identifier: "missed-\(UUID().uuidString)",
            content: missedCallContent(remoteUri: remoteUri, remoteName: remoteName,
                                       onAnotherCall: onAnotherCall, lineLabel: lineLabel),
            trigger: nil
        )
        center.add(request) { error in
            if let error = error {
                AppLog.shared.log("app", "Could not post missed-call notification: \(error)")
            }
        }
    }

    /// Missed-call alerts are stale once the user has opened History.
    static func clearMissedCalls(center: UNUserNotificationCenter = .current()) {
        center.getDeliveredNotifications { delivered in
            let ids = delivered
                .filter { $0.request.content.categoryIdentifier == missedCallCategory }
                .map { $0.request.identifier }
            center.removeDeliveredNotifications(withIdentifiers: ids)
        }
    }
}
