import Foundation
import UserNotifications

/// A problem that only the person can solve. Each gives one local notification.
enum Notice: String, CaseIterable {
    case pairing, addAgain, wrongKey, idDiffers

    var text: String {
        switch self {
        case .pairing: "The iPhone and the Pendant do not agree about their pairing. Remove the Pendant in Settings > Bluetooth, then press Add Pendant."
        case .addAgain: "The iPhone does not know the Pendant any more. Press Add Pendant."
        case .wrongKey: "The Mac does not accept the key. Nothing is sent. Open Receiver and type the key again."
        case .idDiffers: "The Mac has another Pendant ID than this iPhone. Nothing is collected or sent."
        }
    }

    /// After a restart the list of the system can be empty for a moment. So this one waits, and is taken back if it was wrong.
    var delay: TimeInterval? { self == .addAgain ? 120 : nil }
}

/// Which notices were given, so that a problem that stays gives one notification, also when iOS starts the app again.
struct NoticeBook {
    struct Change: Equatable { var give: Set<Notice>, take: Set<Notice> }
    private(set) var given: Set<Notice>

    init(given: Set<Notice>) { self.given = given }

    mutating func update(_ problems: Set<Notice>) -> Change {
        defer { given = problems }
        return Change(give: problems.subtracting(given), take: given.subtracting(problems))
    }
}

@MainActor
final class Notifier {
    private static let storeKey = "PhoneTest.noticesGiven"
    /// The notification center waits for a program of the system. On the main thread, that stopped the whole app for minutes.
    private static let calls = DispatchQueue(label: "PhoneTest.notifications")
    private var book: NoticeBook

    init() { book = NoticeBook(given: Set((UserDefaults.standard.stringArray(forKey: Self.storeKey) ?? []).compactMap(Notice.init))) }

    /// Gives back what changed, for the log.
    func update(_ problems: Set<Notice>) -> NoticeBook.Change {
        let change = book.update(problems)
        guard !change.give.isEmpty || !change.take.isEmpty else { return change }
        UserDefaults.standard.set(book.given.map(\.rawValue), forKey: Self.storeKey)
        let (give, take) = (change.give, change.take.map(\.rawValue))
        Self.calls.async {
            let center = UNUserNotificationCenter.current()
            if !take.isEmpty {
                center.removePendingNotificationRequests(withIdentifiers: take)
                center.removeDeliveredNotifications(withIdentifiers: take)
            }
            for notice in give {
                let content = UNMutableNotificationContent()
                content.title = "Pendant Test"
                content.body = notice.text
                content.sound = .default
                let trigger = notice.delay.map { UNTimeIntervalNotificationTrigger(timeInterval: $0, repeats: false) }
                center.add(UNNotificationRequest(identifier: notice.rawValue, content: content, trigger: trigger))
            }
        }
        return change
    }

    static func askPermission() async -> Bool {
        (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false
    }
}
