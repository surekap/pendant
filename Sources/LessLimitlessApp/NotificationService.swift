import Foundation
@preconcurrency import UserNotifications

/// The only place that talks to the notification center. Permission is asked for after the first good sync
/// (see `BackgroundSync.record`), never at launch.
@MainActor
final class NotificationService {
    static let shared = NotificationService()
    private init() {}

    /// Asks once. Does nothing when the user has already answered.
    func requestAuthorizationIfNeeded() async {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        guard settings.authorizationStatus == .notDetermined else { return }
        _ = try? await center.requestAuthorization(options: [.alert])
    }

    /// True only when the system accepted the notification. False when it is not allowed, or when adding it failed.
    func post(title: String, body: String) async -> Bool {
        let center = UNUserNotificationCenter.current()
        let status = await center.notificationSettings().authorizationStatus
        guard status == .authorized || status == .provisional else { return false }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        do {
            try await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
            return true
        } catch {
            return false
        }
    }
}
