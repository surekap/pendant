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

/// When to ask the Mac who it is. It can be off, and while it is made ready another receiver can answer at its address. So
/// the app asks again by itself.
enum MacAskPlan {
    static let pause: TimeInterval = 55

    /// `iCloudCanHelp`: also in the background somebody must see that Tailscale is silent.
    static func mustAsk(isReady: Bool, isTrouble: Bool, onScreen: Bool, iCloudCanHelp: Bool = false, last: Date?, at now: Date) -> Bool {
        guard !isReady || (isTrouble && (onScreen || iCloudCanHelp)) else { return false }
        return last.map { abs(now.timeIntervalSince($0)) >= (isReady && !onScreen ? Ways.backgroundPause : pause) } ?? true
    }
}

/// When to read the stored pages: one time after each new connection. A read that ended early is tried again after a pause
/// that grows up to an hour, because a connection can stay open for days.
struct SyncPlan {
    static let pauses: [TimeInterval] = [60, 120, 300, 3_600]
    private var running = false
    private var newConnection = false
    private var early = 0
    private(set) var nextTry: Date?

    mutating func becameReady() { (newConnection, early) = (true, 0) }

    /// True when a sync must begin now. Then call `ended`.
    mutating func begin(_ now: Date, asked: Bool = false) -> Bool {
        guard !running, asked || newConnection || nextTry.map({ now >= $0 }) ?? false else { return false }
        if asked { early = 0 }
        (running, newConnection, nextTry) = (true, false, nil)
        return true
    }

    /// Nil: no read ran, so `freed` says nothing.
    mutating func ended(_ outcome: SyncOutcome?, freed: Int, at now: Date) {
        ended(complete: outcome?.completedRead ?? false, freed: outcome == nil ? 0 : freed, at: now)
    }

    /// `freed` pages left the Pendant during this read. Then the next read begins later in the audio, so it is worth it at once.
    /// Each such read frees some pages, so this comes to an end.
    mutating func ended(complete: Bool, freed: Int = 0, at now: Date) {
        running = false
        guard !complete else { early = 0; return }
        guard freed == 0 else { return (early, nextTry) = (0, now) }
        nextTry = now.addingTimeInterval(Self.pauses[min(early, Self.pauses.count - 1)])
        early += 1
    }
}

/// How far a read of the Pendant is, for the screen. The Pendant always sends all its pages, the oldest first.
struct CopyProgress: Equatable {
    var received: Int, onPendant: Int?
    /// Pages that arrived in this read, and are not on the Pendant any more.
    var freed = 0

    private var all: Int? { onPendant.map { $0 + freed } }

    /// Nil when it is not known yet. The end of the read is what says that it is ready, so this stays below 1.
    var share: Double? {
        guard let all, all > 0 else { return nil }
        return min(Double(received) / Double(all), 0.99)
    }

    var text: String {
        guard let share, let all else { return "starting" }
        func audio(_ pages: Int) -> String { ClockTime.minutes(FreeingGate.audio(inPages: pages)) }
        return "\(Int(share * 100))% (\(audio(min(received, all))) of \(audio(all)))"
    }
}

/// When the first new page of a sync arrived, and how many pages had to be read before it. The Pendant sends all its pages
/// after each connection, so this is the part of the delay that comes from the pages that are known already.
struct FirstNewPage {
    private(set) var date: Date?
    private(set) var readBefore = 0
    private let start: (received: Int, new: Int)
    private var wasReset: Bool

    /// With the counters of the sync before: the client sets them to 0 a moment after the start.
    init(received: Int, new: Int) {
        start = (received, new)
        wasReset = received == 0 && new == 0
    }

    mutating func see(received: Int, new: Int, at now: Date) {
        if received < start.received || new < start.new { wasReset = true }
        guard wasReset, date == nil else { return }
        if new > 0 { date = now } else { readBefore = received }
    }
}

/// In the background, iOS can suspend or end the app at any time. Notes that are only in memory must be in the log before.
/// Short wakes can follow each other the whole day, so they write at most one time a minute: what stays in memory then is
/// written at a later wake, with its own times, and only the notes of that minute are lost if iOS ends the app.
enum BeforeSleep {
    static let quiet: TimeInterval = 5, margin: TimeInterval = 8, pause: TimeInterval = 60

    static func mayWrite(last: Date?, at now: Date) -> Bool { last.map { abs(now.timeIntervalSince($0)) >= pause } ?? true }

    /// True when the app has nothing more to do, or no more time.
    static func isOver(lastEvent: Date, isBusy: Bool, remaining: TimeInterval, at now: Date) -> Bool {
        remaining < margin || (!isBusy && now.timeIntervalSince(lastEvent) >= quiet)
    }
}

/// What the iPhone uses to reach the Mac.
struct NetworkFacts: Equatable {
    var isConnected: Bool, usesWiFi: Bool, usesMobile: Bool, isExpensive: Bool, isConstrained: Bool

    var text: String {
        guard isConnected else { return "network=none" }
        return "network=\(usesWiFi ? "wifi" : usesMobile ? "mobile" : "other") expensive=\(isExpensive ? "yes" : "no") constrained=\(isConstrained ? "yes" : "no")"
    }
}

/// When the log may go to the Mac. The end of each upload can wake the app in the background, and each wake writes lines.
/// Without a pause, the log itself would keep the app awake the whole day and spoil the test.
enum LogPace {
    static let pause: TimeInterval = 900
    /// On the screen, through iCloud: each log needs two messages there, and its answer writes the next line.
    static let iCloudPause: TimeInterval = 300

    static func maySend(onScreen: Bool, isICloud: Bool = false, last: Date?, at now: Date) -> Bool {
        guard !onScreen || isICloud, let last else { return true }
        let gap = now.timeIntervalSince(last)
        return gap >= (onScreen ? iCloudPause : pause) || gap < 0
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
