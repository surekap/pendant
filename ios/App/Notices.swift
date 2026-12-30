import Foundation
import UserNotifications

/// A problem that only the person can solve. Each gives one local notification.
enum Notice: String, CaseIterable {
    case pairing, addAgain, wrongKey, idDiffers, storageFull, storageLow, storedPages, freeing

    var text: String {
        switch self {
        case .pairing: "The iPhone and the Pendant do not agree about their pairing. Remove the Pendant in Settings > Bluetooth, then press Add Pendant in this app."
        case .addAgain: "The iPhone does not know the Pendant any more. Press Add Pendant."
        case .wrongKey: "The Mac does not accept the key. Nothing is sent. Press Link again, and scan the code on the Mac."
        case .idDiffers: "The Mac has another Pendant ID than this iPhone. Nothing is collected or sent."
        case .storageFull: "The iPhone is full. New recordings cannot be stored. Make free space now."
        case .storageLow: "The iPhone has little free space. Make some free, or new recordings cannot be stored soon."
        case .storedPages: "There is a problem with the stored recordings. Open the app and look at its state."
        case .freeing: "The Pendant's space is not freed any more. It can get full. Open the app and look at its state."
        }
    }

    /// Is there a problem with the freeing? Nil: nobody can say now. The client writes its note before each command and removes
    /// it after a good result. So while it works, the note says nothing. At a start, a note is from a command that had no end.
    static func freeing(hasProblem: Bool, isBusy: Bool, wasRead: Bool) -> Bool? {
        if isBusy { return nil }
        return hasProblem ? true : wasRead ? false : nil
    }

    /// After a restart the list of the system can be empty for a moment. So this one waits, and is taken back if it was wrong.
    var delay: TimeInterval? { self == .addAgain ? 120 : nil }
}

/// The free space of the iPhone. It must be clearly better before a warning ends, or the warning comes again and again.
enum SpaceWatch {
    static let full: Int64 = 200_000_000, low: Int64 = 1_000_000_000

    static func notice(free: Int64?, before: Set<Notice>) -> Notice? {
        guard let free else { return nil }
        if free < (before.contains(.storageFull) ? full * 3 / 2 : full) { return .storageFull }
        return free < (before.isDisjoint(with: [.storageFull, .storageLow]) ? low : low * 3 / 2) ? .storageLow : nil
    }
}

/// A problem that grows with time. The notification is given to iOS before, so that it also comes when the app does not run.
enum TimedNotice: String, CaseIterable {
    case noCopy, macAway, bluetoothOff, signature

    static let day: TimeInterval = 86_400, bluetooth: TimeInterval = 3_600

    /// When each must come. One that is not in the list is not needed. `lastCopy` is nil when nothing is collected.
    static func dates(lastCopy: Date?, oldestWaiting: Date?, lastConfirmed: Date, bluetoothOffSince: Date?, signature: Signature?) -> [TimedNotice: Date] {
        var dates: [TimedNotice: Date] = [:]
        dates[.noCopy] = lastCopy?.addingTimeInterval(day)
        dates[.macAway] = oldestWaiting.map { max($0, lastConfirmed).addingTimeInterval(day) }
        dates[.bluetoothOff] = bluetoothOffSince?.addingTimeInterval(bluetooth)
        dates[.signature] = signature?.warning
        return dates
    }

    func text(signature: Signature?) -> String {
        switch self {
        case .noCopy: "Nothing came from the Pendant for 24 hours. Is it charged, and near the iPhone? Open the app to see its state."
        case .macAway: "Audio waits for the Mac for 24 hours. Is Tailscale on, is the Mac awake, and has it free space? The audio is safe on this iPhone."
        case .bluetoothOff: "The app sees no Bluetooth for an hour, so nothing is collected from the Pendant. If Bluetooth is on, close Chinwaggle in the app switcher and open it again. If it is off, turn it on."
        case .signature: "This app works only until \(signature?.end.formatted(.dateTime.day().month(.wide)) ?? "soon"). Install it again from the Mac before that."
        }
    }
}

/// Which of them iOS has. The times move with each page, so a small difference does not count.
struct TimedBook {
    static let step: TimeInterval = 900
    private(set) var given: [String: Date]
    init(given: [String: Date]) { self.given = given }

    /// `nil`: take it back.
    mutating func update(_ dates: [TimedNotice: Date]) -> [TimedNotice: Date?] {
        var change: [TimedNotice: Date?] = [:]
        for notice in TimedNotice.allCases {
            let old = given[notice.rawValue]
            if let new = dates[notice] {
                guard old.map({ abs(new.timeIntervalSince($0)) >= Self.step }) ?? true else { continue }
                change[notice] = .some(new)
                given[notice.rawValue] = new
            } else if old != nil {
                change[notice] = .some(nil)
                given[notice.rawValue] = nil
            }
        }
        return change
    }
}

/// Which notices were given, so that a problem that stays gives one notification, also when iOS starts the app again.
struct NoticeBook {
    struct Change: Equatable { var give: Set<Notice>, take: Set<Notice> }
    private(set) var given: Set<Notice>

    init(given: Set<Notice>) { self.given = given }

    /// `unknown`: it cannot be said now if the problem is over, for example just after a start. What was given stays given.
    mutating func update(_ problems: Set<Notice>, unknown: Set<Notice> = []) -> Change {
        let now = problems.union(given.intersection(unknown))
        defer { given = now }
        return Change(give: now.subtracting(given), take: given.subtracting(now))
    }
}

@MainActor
final class Notifier {
    private static let storeKey = "Phone.noticesGiven", timedKey = "Phone.timedNotices", allowedKey = "Phone.noticesAllowed"
    /// The notification center waits for a program of the system. On the main thread, that stopped the whole app for minutes.
    private static let calls = DispatchQueue(label: "Phone.notifications")
    private var book: NoticeBook
    private var timed = TimedBook(given: UserDefaults.standard.dictionary(forKey: timedKey) as? [String: Date] ?? [:])
    var given: Set<Notice> { book.given }

    init() { book = NoticeBook(given: Set((UserDefaults.standard.stringArray(forKey: Self.storeKey) ?? []).compactMap(Notice.init))) }

    /// Gives back what changed, for the log.
    func update(_ problems: Set<Notice>, unknown: Set<Notice>) -> NoticeBook.Change {
        let change = book.update(problems, unknown: unknown)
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
                content.title = "Pendant"
                content.body = notice.text
                content.sound = .default
                let trigger = notice.delay.map { UNTimeIntervalNotificationTrigger(timeInterval: $0, repeats: false) }
                center.add(UNNotificationRequest(identifier: notice.rawValue, content: content, trigger: trigger))
            }
        }
        return change
    }

    /// Gives the timed notices to iOS, or takes them back.
    func schedule(_ dates: [TimedNotice: Date]) {
        let change = timed.update(dates)
        guard !change.isEmpty else { return }
        UserDefaults.standard.set(timed.given, forKey: Self.timedKey)
        Self.calls.async {
            let center = UNUserNotificationCenter.current()
            for (notice, date) in change {
                // A message that was shown stays only while it is true. A request with the same name replaces the old one.
                center.removeDeliveredNotifications(withIdentifiers: [notice.rawValue])
                guard let date else { center.removePendingNotificationRequests(withIdentifiers: [notice.rawValue]); continue }
                let content = UNMutableNotificationContent()
                content.title = "Pendant"
                content.body = notice.text(signature: Signature.own)
                content.sound = .default
                let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(5, date.timeIntervalSinceNow), repeats: false)
                center.add(UNNotificationRequest(identifier: notice.rawValue, content: content, trigger: trigger))
            }
        }
    }

    /// Asks the person one time, while the app is on the screen. Nothing waits for the answer. `answered` says if it is new.
    func askPermission(answered: @escaping @MainActor (Bool) -> Void) {
        #if targetEnvironment(simulator)
        if MadeUpStart.link != nil { return } // nobody is there to answer, and the question covers the screen
        #endif
        Task {
            let isAllowed = (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false
            guard UserDefaults.standard.object(forKey: Self.allowedKey) as? Bool != isAllowed else { return }
            UserDefaults.standard.set(isAllowed, forKey: Self.allowedKey)
            // iOS did not take what was given before.
            if isAllowed { (book, timed) = (NoticeBook(given: []), TimedBook(given: [:])) }
            answered(isAllowed)
        }
    }
}

/// `PendantKit` speaks to a person at a Mac. These are the same texts for the iPhone.
enum PhoneText {
    static func of(_ text: String) -> String {
        [("System Settings > Bluetooth", "Settings > Bluetooth"), ("the Mac and the pendant", "the iPhone and the Pendant"), ("this Mac", "this iPhone"),
         ("the pendant", "the Pendant"), ("The pendant", "The Pendant")].reduce(text) { $0.replacingOccurrences(of: $1.0, with: $1.1) }
    }
}
