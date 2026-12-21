import Foundation
import UIKit
import UserNotifications

/// Shows a finished reply as a local notification so it can be read on
/// the Lock Screen when a turn completes while the app is not in front
/// (phone locked, or the user switched apps while waiting — the exact
/// situation the background-wait fix keeps alive).
///
/// Design choices:
/// - Posted at `finishTurn`, the moment the reply text is final.
/// - Only when the app is NOT active: in the foreground the reply text
///   is already on screen, so a banner would just duplicate it. A
///   foreground-presentation suppressor is installed as a second guard
///   in case the app comes forward between posting and delivery.
/// - No sound: the reply is being spoken aloud at the same time.
/// - Mock replies are skipped — they are placeholders, not answers.
/// - Authorization is requested lazily on the first finished turn (and
///   from the settings toggle); if granted at that moment, that first
///   reply is posted too.
enum ReplyNotifier {
    static let enabledDefaultsKey = "replyNotificationEnabled"

    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: enabledDefaultsKey) as? Bool ?? true
    }

    /// Ask for notification permission if it has never been decided.
    /// Safe to call repeatedly.
    static func requestAuthorizationIfNeeded() {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .notDetermined else { return }
            center.requestAuthorization(options: [.alert]) { _, _ in }
        }
    }

    static func notify(replyText: String, isMock: Bool) {
        guard isEnabled, !isMock else { return }
        guard UIApplication.shared.applicationState != .active else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = ForegroundNotificationSuppressor.shared
        center.getNotificationSettings { settings in
            switch settings.authorizationStatus {
            case .notDetermined:
                center.requestAuthorization(options: [.alert]) { granted, _ in
                    if granted { post(replyText: replyText) }
                }
            case .authorized, .provisional, .ephemeral:
                post(replyText: replyText)
            default:
                break
            }
        }
    }

    private static func post(replyText: String) {
        DispatchQueue.main.async {
            // Re-check on the main thread: if the user brought the app
            // forward while authorization was being resolved, the reply
            // is visible in-app and a banner would only duplicate it.
            guard UIApplication.shared.applicationState != .active else { return }
            let content = UNMutableNotificationContent()
            content.title = "Muse の返信"
            content.body = replyText
            content.threadIdentifier = "ring-reply"
            // No sound on purpose: the same reply is spoken aloud.
            let request = UNNotificationRequest(
                identifier: "reply-\(UUID().uuidString)",
                content: content,
                trigger: nil
            )
            UNUserNotificationCenter.current().add(request)
        }
    }
}

/// Suppresses banners for notifications delivered while the app is in
/// the foreground (the reply is already shown in-app then).
private final class ForegroundNotificationSuppressor:
    NSObject, UNUserNotificationCenterDelegate {
    static let shared = ForegroundNotificationSuppressor()

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        []
    }
}
