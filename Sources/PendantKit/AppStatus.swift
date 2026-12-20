import Domain
import Foundation

/// The facts the menu bar icon is chosen from. Everything the app knows about the Pendant, the Mac and the last
/// sync, as plain values, so that `AppStatus.current` is pure and can be tested without Bluetooth.
public struct AppStatusInput: Equatable, Sendable {
    public var connection: PendantClientState
    public var isSyncing: Bool
    /// A connection request is open and the Pendant is not in range yet.
    public var isWaiting: Bool
    /// The Mac and the Pendant disagree about their pairing.
    public var needsPairingReset: Bool
    /// The text of an error from saving pages in the local vault. Nil when there is none.
    public var vaultError: String?
    /// Free space on the volume of the library folder. `Int64.max` while it is not known yet.
    public var freeDiskBytes: Int64
    /// The problem of the last sync that really ran. See `SyncAttempt.problem(replacing:)`.
    public var lastProblem: String?
    /// False when no Pendant was ever paired with this Mac.
    public var isSetUp: Bool
    /// The user pressed Disconnect, so the app does not look for the Pendant.
    public var isStopped: Bool
    /// Set when the iPhone collects. Then nothing about Bluetooth on this Mac matters.
    public var phone: Phone?

    public enum Phone: Equatable, Sendable { case ready, problem(String) }

    public init(connection: PendantClientState, isSyncing: Bool = false, isWaiting: Bool = false,
                needsPairingReset: Bool = false, vaultError: String? = nil, freeDiskBytes: Int64 = .max,
                lastProblem: String? = nil, isSetUp: Bool = true, isStopped: Bool = false,
                phone: Phone? = nil) {
        self.connection = connection
        self.isSyncing = isSyncing
        self.isWaiting = isWaiting
        self.needsPairingReset = needsPairingReset
        self.vaultError = vaultError
        self.freeDiskBytes = freeDiskBytes
        self.lastProblem = lastProblem
        self.isSetUp = isSetUp
        self.isStopped = isStopped
        self.phone = phone
    }
}

/// What the menu bar icon shows.
public enum AppStatus: Equatable, Sendable {
    case connected, syncing, outOfRange
    /// After Disconnect. The Pendant may be near.
    case disconnected
    /// The user stopped Bluetooth in the app, or never started it.
    case bluetoothNotUsed
    /// The iPhone collects, and can reach this Mac.
    case phoneCollects
    case problem(String)

    public static let permissionProblem = "Allow Bluetooth for Pendant in System Settings."
    public static let bluetoothOffProblem = "Bluetooth is off."
    public static let pairingProblem = "Pairing failed. Remove the Pendant in System Settings > Bluetooth, then connect again."
    public static let diskProblem = "The disk is almost full."
    public static let lowDiskBytes: Int64 = 1_000_000_000

    /// The first problem wins, in this order: permission, Bluetooth, pairing, disk, vault, last sync.
    /// With no problem: syncing, connected, not in use, disconnected by the user, or out of range.
    public static func current(_ input: AppStatusInput) -> AppStatus {
        if let phone = input.phone {
            if input.freeDiskBytes < lowDiskBytes { return .problem(diskProblem) }
            if case .problem(let text) = phone { return .problem(text) }
            return input.isSyncing ? .syncing : .phoneCollects
        }
        if input.connection == .unauthorized { return .problem(permissionProblem) }
        if input.connection == .bluetoothUnavailable { return .problem(bluetoothOffProblem) }
        if input.needsPairingReset { return .problem(pairingProblem) }
        if input.freeDiskBytes < lowDiskBytes { return .problem(diskProblem) }
        if let vault = input.vaultError, !vault.isEmpty { return .problem(vault) }
        if let last = input.lastProblem, !last.isEmpty { return .problem(last) }
        if input.isSyncing { return .syncing }
        if input.connection == .ready { return .connected }
        if input.connection == .disabled { return .bluetoothNotUsed }
        if input.connection == .disconnected, input.isStopped { return .disconnected }
        return .outOfRange
    }

    /// The icon's name in words, for VoiceOver.
    public var accessibilityLabel: String {
        switch self {
        case .connected: "Pendant connected"
        case .syncing: "Pendant syncing"
        case .outOfRange: "Pendant out of range"
        case .disconnected: "Pendant disconnected"
        case .bluetoothNotUsed: "Pendant app does not use Bluetooth now"
        case .phoneCollects: "The iPhone collects from the Pendant"
        case .problem(let text): "Pendant problem: \(text)"
        }
    }
}

/// Times in the menu: "14:32" for today, "19 Dec, 14:32" for another day. The calendar, locale and time zone are
/// parameters, so a test does not depend on the Mac it runs on.
public enum MenuTime {
    public static func text(_ date: Date, now: Date, calendar: Calendar = .current,
                            locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        var calendar = calendar
        calendar.timeZone = timeZone
        func format(_ template: String) -> String {
            let formatter = DateFormatter()
            formatter.calendar = calendar
            formatter.locale = locale
            formatter.timeZone = timeZone
            formatter.setLocalizedDateFormatFromTemplate(template)
            return formatter.string(from: date)
        }
        let time = format("jm")
        return calendar.isDate(date, inSameDayAs: now) ? time : "\(format("dMMM")), \(time)"
    }
}

/// The three status lines at the top of the menu.
public enum MenuLines {
    /// "Pendant: connected, battery 82%". In the problem state this is the problem text itself.
    public static func pendant(status: AppStatus, isSetUp: Bool, batteryPercent: Int?) -> String {
        if case .problem(let text) = status { return text }
        if status == .phoneCollects { return "Pendant: the iPhone collects" }
        guard isSetUp else { return "Pendant: not set up" }
        switch status {
        case .connected, .syncing:
            let word = status == .syncing ? "syncing" : "connected"
            return batteryPercent.map { "Pendant: \(word), battery \($0)%" } ?? "Pendant: \(word)"
        case .outOfRange, .problem, .phoneCollects:
            return "Pendant: out of range"
        case .disconnected:
            return "Pendant: disconnected"
        case .bluetoothNotUsed:
            return "Pendant: Bluetooth is not in use"
        }
    }

    /// "iPhone: last contact 14:32, 120 pages today".
    public static func phone(_ contact: PhoneContact, now: Date, calendar: Calendar = .current,
                             locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        guard let last = contact.last else { return "iPhone: no contact yet" }
        let pages = contact.pagesToday(now: now, calendar: calendar)
        return "iPhone: last contact \(MenuTime.text(last, now: now, calendar: calendar, locale: locale, timeZone: timeZone)), "
            + (pages == 1 ? "1 page today" : "\(pages) pages today")
    }

    /// "Last sync: 14:32, 3 new recordings".
    public static func lastSync(lastSuccess: Date?, importedCount: Int?, now: Date, calendar: Calendar = .current,
                                locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        guard let lastSuccess else { return "Last sync: not yet" }
        let time = MenuTime.text(lastSuccess, now: now, calendar: calendar, locale: locale, timeZone: timeZone)
        guard let importedCount else { return "Last sync: \(time)" }
        let count = importedCount == 0 ? "no new recordings"
            : importedCount == 1 ? "1 new recording" : "\(importedCount) new recordings"
        return "Last sync: \(time), \(count)"
    }
}

/// Written by `lesslimitless export-done` (the SecondBrain export) into `secondbrain.json` in the library folder.
public struct ExportReceipt: Equatable, Sendable {
    public var importedAt: Date
    public init(importedAt: Date) { self.importedAt = importedAt }

    public static let fileName = "secondbrain.json"

    /// Nil when the file is missing, cannot be read, or has no readable `importedAt` (an ISO 8601 date).
    /// All of these mean "not connected yet".
    public static func read(in folder: URL) -> ExportReceipt? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(fileName)) else { return nil }
        return parse(data)
    }

    public static func parse(_ data: Data) -> ExportReceipt? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = object["importedAt"] as? String, let date = date(from: text) else { return nil }
        return ExportReceipt(importedAt: date)
    }

    /// An ISO 8601 date and time, with or without fractions of a second. Anything else is nil.
    public static func date(from text: String) -> Date? {
        let plain = ISO8601DateFormatter()
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return plain.date(from: text) ?? fractional.date(from: text)
    }

    /// Writes `{"importedAt": "<ISO time>"}` in one step, so a crash cannot leave half a file. The folder must exist.
    /// Fractions of a second are kept when there are any, so that `read` gives back the same time.
    public func write(in folder: URL) throws {
        let formatter = ISO8601DateFormatter()
        if importedAt.timeIntervalSince1970.rounded(.down) != importedAt.timeIntervalSince1970 {
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        }
        let data = try JSONSerialization.data(withJSONObject: ["importedAt": formatter.string(from: importedAt)], options: [.sortedKeys])
        try data.write(to: folder.appendingPathComponent(Self.fileName), options: .atomic)
    }
}

public enum SecondBrainLine {
    public static let freshSeconds: TimeInterval = 15 * 60

    public static func text(receipt: ExportReceipt?, now: Date, calendar: Calendar = .current,
                            locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        guard let receipt else { return "SecondBrain: not connected yet" }
        if now.timeIntervalSince(receipt.importedAt) <= freshSeconds { return "SecondBrain: up to date" }
        let time = MenuTime.text(receipt.importedAt, now: now, calendar: calendar, locale: locale, timeZone: timeZone)
        return "SecondBrain: last update \(time)"
    }
}

/// When to tell the user that no sync has worked for a long time.
public enum StaleSyncAlert {
    public static let defaultLimitHours = 24.0

    /// Due when the last good sync is `limitHours` old or older, and no alert was sent since that sync.
    /// Never due when no sync ever worked, because then no Pendant is set up yet.
    public static func isDue(now: Date, lastSuccess: Date?, lastAlert: Date?, limitHours: Double) -> Bool {
        guard let lastSuccess else { return false }
        if let lastAlert, lastAlert > lastSuccess { return false }
        return now.timeIntervalSince(lastSuccess) >= limitHours * 3600
    }
}

/// Work that may run at most once in an interval, for example reading the free disk space.
public enum RefreshGate {
    public static func isDue(now: Date, last: Date?, interval: TimeInterval) -> Bool {
        guard let last else { return true }
        return now.timeIntervalSince(last) >= interval || now < last
    }
}

public extension SyncAttempt {
    /// The problem to show after this attempt, given the one shown before it.
    /// Only a sync that really ran changes it. A completed read with a good import replaces it with its own problem
    /// (missing or encrypted pages), or clears it. A failure sets its own text (the sync's problem, else the import's error). An interrupted sync, a held one and a skipped one leave it as it was, because a
    /// lost link is normal when the Pendant goes out of range.
    func problem(replacing older: String?) -> String? {
        guard case .completed(let outcome, _, let importFailed, let importError) = self else { return older }
        if completedReadAndImport { return outcome.problem }
        let importProblem = importFailed ? (importError ?? "The import into the library failed.") : nil
        // A lost link is normal when the Pendant goes out of range. What it cut short says nothing about a problem,
        // except an error of the import itself.
        if outcome.finish == .interrupted { return importProblem ?? older }
        return outcome.problem ?? importProblem ?? older
    }
}

/// The last completed sync and the problem of the last one that had one, kept together across launches.
public struct LastSyncState: Codable, Equatable, Sendable {
    /// When a read last got to the end and its import worked (`SyncAttempt.completedReadAndImport`), also when pages
    /// were missing or encrypted. The name is from the first version, and saved data uses it.
    public var lastSuccess: Date?
    /// Recordings that sync created. Nil for a time saved by an older version, which did not keep a count.
    public var newRecordings: Int?
    public var problem: String?

    public init(lastSuccess: Date? = nil, newRecordings: Int? = nil, problem: String? = nil) {
        self.lastSuccess = lastSuccess
        self.newRecordings = newRecordings
        self.problem = problem
    }

    public static let defaultsKey = "Pendant.lastSyncState"
    /// Where the first version kept the time alone.
    public static let legacyTimeKey = "Pendant.lastSuccessfulSync"

    public static func load(from defaults: UserDefaults) -> LastSyncState {
        if let data = defaults.data(forKey: defaultsKey), let state = try? JSONDecoder().decode(LastSyncState.self, from: data) {
            return state
        }
        return LastSyncState(lastSuccess: defaults.object(forKey: legacyTimeKey) as? Date)
    }

    public func save(to defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.defaultsKey) }
    }

    /// Time and count change together, and only after a completed read and import. The problem is then that sync's own,
    /// or none. An older problem is kept only while no sync completes.
    public func after(_ attempt: SyncAttempt, now: Date) -> LastSyncState {
        var next = self
        if attempt.completedReadAndImport, case .completed(_, let imported, _, _) = attempt {
            next.lastSuccess = now
            next.newRecordings = imported
        }
        next.problem = attempt.problem(replacing: problem)
        return next
    }
}

/// Lets one stale-sync check run at a time, and none in the first minutes after launch or wake, when the Pendant
/// has not had time to reconnect and sync.
public struct StaleCheckGate: Sendable {
    public static let quietSeconds: TimeInterval = 10 * 60
    private var quietUntil: Date
    private var running = false

    public init(launchedAt: Date) { quietUntil = launchedAt.addingTimeInterval(Self.quietSeconds) }

    public mutating func noteWake(at date: Date) { quietUntil = date.addingTimeInterval(Self.quietSeconds) }

    public mutating func begin(now: Date) -> Bool {
        guard !running, now >= quietUntil else { return false }
        running = true
        return true
    }

    public mutating func end() { running = false }

    /// The shortest wait before a skipped check tries again, so that a retry loop cannot spin.
    public static let minimumRetrySeconds: TimeInterval = 1

    /// How long until the quiet time ends, when it has not ended. A check that `begin` skipped for this reason runs
    /// again then, and not a whole interval later. Nil when the quiet time is over, also while a check is running.
    public func quietRemaining(now: Date) -> TimeInterval? {
        guard now < quietUntil else { return nil }
        return max(quietUntil.timeIntervalSince(now), Self.minimumRetrySeconds)
    }
}
