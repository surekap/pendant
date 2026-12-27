import Foundation
@preconcurrency import UserNotifications

/// The only place that talks to the notification center. Permission is asked for after the first good sync
/// (see `BackgroundSync.record`), never at launch.
@MainActor
final class NotificationService: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationService()
    /// What a notification does when the user selects it.
    private var actions: [String: @MainActor () -> Void] = [:]

    private override init() { super.init() }

    /// Asks once. Does nothing when the user has already answered.
    func requestAuthorizationIfNeeded() async {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        guard settings.authorizationStatus == .notDetermined else { return }
        _ = try? await center.requestAuthorization(options: [.alert])
    }

    /// True only when the system accepted the notification. False when it is not allowed, or when adding it failed.
    func post(title: String, body: String, onSelect: (@MainActor () -> Void)? = nil) async -> Bool {
        let center = UNUserNotificationCenter.current()
        let status = await center.notificationSettings().authorizationStatus
        guard status == .authorized || status == .provisional else { return false }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        let id = UUID().uuidString
        if let onSelect {
            center.delegate = self
            actions[id] = onSelect
        }
        do {
            try await center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
            return true
        } catch {
            actions[id] = nil
            return false
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let id = response.notification.request.identifier
        await MainActor.run { actions.removeValue(forKey: id)?() }
    }

    /// A question shows also while the app is in front. The others stay as they were.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        let id = notification.request.identifier
        return await MainActor.run { actions[id] != nil } ? [.banner, .list] : []
    }
}
