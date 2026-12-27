import Foundation

/// Decides when reading the pendant's stored pages is done. The pendant sends no "done" message, and a
/// pendant that is listening keeps producing pages and status messages, so "nothing arrived for a while"
/// alone can wait forever. These end a read, in this order:
/// - caught up: every page the pendant held when the sync began is here, by index. If its first status did not
///   say which pages those are, as many pages arrived as it said it held;
/// - idle: no page arrived for the idle time;
/// - idle: the end of the range has passed, and no missing page arrived for `missingPageWait`;
/// - timed out: the read is old, and it makes no progress. So a long backlog is read to its end at any speed, and a sync
///   can still never hang.
/// Neither kind of idle ends a read while received pages are still being handled, for example during a slow write.
struct PendantSyncGate {
    enum Finish: Equatable { case caughtUp, idle, timedOut }
    enum Page { case stored, flagged, failed }

    static let missingPageWait: TimeInterval = 5

    /// Pages the pendant reported holding at the start; nil until its first status arrives.
    private(set) var targetPages: Int?
    private var statusSeen = false
    /// Which pages arrived in this read.
    private(set) var coverage = PageCoverage()
    /// When the wait for missing pages began, and how many were missing then.
    private var wait: (since: TimeInterval, missing: Int)?
    /// When a page arrived last that this read did not have yet.
    private var lastProgress: TimeInterval = 0
    private let shortestLimit: TimeInterval
    private let longestStall: TimeInterval
    /// The most pages a Pendant can hold. A status with a higher number is wrong. Then every new page would look like
    /// progress for ever, so the read gets a fixed limit.
    static let mostPages = 95_232
    static let limitWithAWrongNumber = Double(mostPages) / 10

    init(shortestLimit: TimeInterval = 15 * 60, longestStall: TimeInterval = 5 * 60) {
        self.shortestLimit = shortestLimit
        self.longestStall = longestStall
    }

    /// The first status decides which pages the read is about (`PendantDeviceStatus.heldPages`), also when it names
    /// none: an empty pendant has no range. The target is the first count above 0. Later counts include pages
    /// written live since.
    mutating func noteStatus(usedPages: Int?, range: ClosedRange<Int>? = nil, at elapsed: TimeInterval = 0) {
        guard let usedPages else { return }
        if targetPages == nil, usedPages > 0 { targetPages = usedPages }
        guard !statusSeen else { return }
        statusSeen = true
        if let range { coverage.setRange(oldest: range.lowerBound, newest: range.upperBound) }
        updateWait(at: elapsed)
    }

    /// A page arrived and was handled. `elapsed` is the time since the read began, like in `finish`.
    mutating func notePage(_ page: Page, index: Int, at elapsed: TimeInterval) {
        if page != .failed, coverage.needs(index) { lastProgress = elapsed }
        switch page {
        case .stored: coverage.stored(index)
        case .flagged: coverage.flagged(index)
        case .failed: coverage.arrived(index)
        }
        updateWait(at: elapsed)
    }

    /// The pendant begins with its oldest page. What came before belongs to an older read, and the pages come again.
    mutating func startAgain(at elapsed: TimeInterval) {
        coverage.startAgain()
        (wait, lastProgress) = (nil, elapsed)
    }

    /// The pendant freed its pages up to this one. That is no progress of the read.
    mutating func drop(through index: Int) { coverage.drop(through: index) }

    /// While a checkpoint runs, nobody judges if the pendant is quiet. So the wait for missing pages begins again after it.
    mutating func checkpointEnded(at elapsed: TimeInterval) {
        if let wait { self.wait = (elapsed, wait.missing) }
    }

    /// The wait begins when the end of the range has arrived, and again whenever a missing page arrives: a page
    /// written during the sync can come before the backlog, and must not cut the backlog short.
    private mutating func updateWait(at elapsed: TimeInterval) {
        guard coverage.hasReachedEnd else { return }
        let missing = coverage.missing.count
        if let wait, missing >= wait.missing { return }
        wait = (elapsed, missing)
    }

    /// `unhandled` is how many received messages are not handled yet.
    func finish(pagesReceived: Int, elapsed: TimeInterval, isIdle: Bool, unhandled: Int) -> Finish? {
        if coverage.range != nil {
            if coverage.isComplete { return .caughtUp }
        } else if let targetPages, pagesReceived >= targetPages {
            return .caughtUp
        }
        if unhandled == 0 {
            if isIdle { return .idle }
            if let wait, elapsed - wait.since >= Self.missingPageWait { return .idle }
        }
        return isOutOfTime(elapsed) ? .timedOut : nil
    }

    private func isOutOfTime(_ elapsed: TimeInterval) -> Bool {
        guard elapsed >= shortestLimit else { return false }
        // Nobody knows what the pendant holds, so nobody can say what progress is.
        guard let pages = coverage.range?.count ?? targetPages else { return true }
        guard pages <= Self.mostPages else { return elapsed >= Self.limitWithAWrongNumber }
        return elapsed - lastProgress >= longestStall
    }
}

/// Monotonic timestamps at the final BLE fragment and after verified ingestion.
/// Exclude status notifications, device errors and the trailing idle wait.
struct PendantTransferMetrics {
    private var first: TimeInterval?
    private var last: TimeInterval = 0
    private var count = 0
    private var delay: TimeInterval = 0

    mutating func record(received: TimeInterval, stored: TimeInterval) {
        first = min(first ?? received, received)
        last = max(last, received)
        count += 1
        delay += max(0, stored - received)
    }

    var pagesPerSecond: Double? {
        guard let first, last > first else { return nil }
        return Double(count - 1) / (last - first)
    }

    var averageIngestMilliseconds: Double? {
        count == 0 ? nil : delay * 1000 / Double(count)
    }
}
