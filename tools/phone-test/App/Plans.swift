import Foundation
import PendantKit

/// What the app does when it starts, also when iOS starts it in the background. The order is fixed: no collecting before
/// the Pendant ID of the Mac is saved.
enum WakePlan {
    enum Step: Equatable { case waitForFirstUnlock, getTheID, stopIDDiffers, addPendant, collect }

    static func step(unlocked: Bool, hasSavedID: Bool, idDiffers: Bool, remembersPendant: Bool) -> Step {
        guard unlocked else { return .waitForFirstUnlock }
        guard !idDiffers else { return .stopIDDiffers }
        guard hasSavedID else { return .getTheID }
        return remembersPendant ? .collect : .addPendant
    }
}

enum PendantIdentity {
    enum Result: Equatable { case same, differs }

    /// `pageIDs` are the IDs in the names of the stored pages. On an empty library the ID of the Mac is saved. An ID that is
    /// there already is never replaced.
    static func settle(_ store: PendantIDStore, pageIDs: Set<String>, fromMac id: String) throws -> Result {
        if let saved = try store.saved() { return saved == id ? .same : .differs }
        guard pageIDs.isEmpty else { return .differs }
        return try store.resolve(vaultIDs: [], connected: id) == id ? .same : .differs
    }
}

/// When to read the stored pages: one time after each new connection. A read that ended early is tried again after the next
/// connection, or after a pause that grows.
struct SyncPlan {
    static let pauses: [TimeInterval] = [60, 120, 300, 900]
    private var running = false
    private var newConnection = false
    private var early = 0
    private(set) var nextTry: Date?

    mutating func becameReady() { newConnection = true }

    /// True when a sync must begin now. Then call `ended`.
    mutating func begin(_ now: Date, asked: Bool = false) -> Bool {
        guard !running, asked || newConnection || nextTry.map({ now >= $0 }) ?? false else { return false }
        (running, newConnection, nextTry) = (true, false, nil)
        return true
    }

    mutating func ended(complete: Bool, at now: Date) {
        running = false
        guard !complete else { early = 0; return }
        nextTry = now.addingTimeInterval(Self.pauses[min(early, Self.pauses.count - 1)])
        early += 1
    }
}

/// Pages that arrive one after the other give one line in the log.
struct PageGroup {
    static let quiet: TimeInterval = 60, longest: TimeInterval = 600
    private var count = 0, first = 0, last = 0
    private var began = Date.distantPast, ended = Date.distantPast

    /// Gives the line of the group before, when these pages begin a new one.
    mutating func add(_ numbers: [Int], at now: Date) -> String? {
        guard let low = numbers.min(), let high = numbers.max() else { return nil }
        let line = now.timeIntervalSince(ended) > Self.quiet || now.timeIntervalSince(began) > Self.longest ? finish() : nil
        if count == 0 { (began, first, last) = (now, low, high) }
        (count, first, last, ended) = (count + numbers.count, min(first, low), max(last, high), now)
        return line
    }

    func isQuiet(at now: Date) -> Bool { now.timeIntervalSince(ended) > Self.quiet }

    mutating func finish() -> String? {
        guard count > 0 else { return nil }
        defer { self = PageGroup() }
        return "pages new=\(count) first=\(first) last=\(last) seconds=\(Int(ended.timeIntervalSince(began)))"
    }
}

/// The answers to many uploads give one line: how many of each kind, and the first and last page number of them.
struct UploadTally {
    private var kinds: [String: Int] = [:]
    private var first = Int.max, last = Int.min

    mutating func note(_ kind: String, page: Int) {
        kinds[kind, default: 0] += 1
        (first, last) = (min(first, page), max(last, page))
    }

    mutating func finish() -> String? {
        guard !kinds.isEmpty else { return nil }
        defer { self = UploadTally() }
        return "uploads \(kinds.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")) first=\(first) last=\(last)"
    }
}

/// When the log may go to the Mac. The end of each upload can wake the app in the background, and each wake writes lines.
/// Without a pause, the log itself would keep the app awake the whole day and spoil the test.
enum LogPace {
    static let pause: TimeInterval = 900

    static func maySend(onScreen: Bool, last: Date?, at now: Date) -> Bool {
        guard !onScreen, let last else { return true }
        let gap = now.timeIntervalSince(last)
        return gap >= pause || gap < 0
    }
}

/// iOS tries an upload again by itself for a long time and says nothing. So the log says when no answer comes.
struct SilenceWatch {
    static let first: TimeInterval = 300, again: TimeInterval = 1_800
    private var since: Date?, noted: Date?

    /// The seconds without an answer, when it is time for a line.
    mutating func check(open: Int, at now: Date) -> Int? {
        guard open > 0 else { self = SilenceWatch(); return nil }
        guard let since else { since = now; return nil }
        guard now.timeIntervalSince(since) >= Self.first, noted.map({ now.timeIntervalSince($0) >= Self.again }) ?? true else { return nil }
        noted = now
        return Int(now.timeIntervalSince(since))
    }

    mutating func answerCame() { self = SilenceWatch() }
}

/// A task that looks every `step` seconds sees a long gap when iOS suspended the app.
struct AwakeClock {
    static let step: TimeInterval = 30
    private var last: Date
    init(_ now: Date) { last = now }

    /// The seconds of a gap that is longer than a late step.
    mutating func seen(_ now: Date) -> Int? {
        let gap = now.timeIntervalSince(last)
        last = now
        return gap > 2 * Self.step ? Int(gap) : nil
    }
}

/// `UIApplication.isProtectedDataAvailable` is also false while an unlocked iPhone is locked again, when the files of this
/// app can be read. So the first unlock is seen in a file with the same protection as the others.
enum FirstUnlock {
    static func isOver(mark: URL) -> Bool {
        if FileManager.default.fileExists(atPath: mark.path) { return (try? Data(contentsOf: mark)) != nil }
        do {
            try FileManager.default.createDirectory(at: mark.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("1".utf8).write(to: mark, options: .completeFileProtectionUntilFirstUserAuthentication)
            return true
        } catch {
            return false
        }
    }
}
