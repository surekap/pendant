import Foundation

/// Decides when reading the pendant's stored pages is done. The pendant sends no "done" message, and a
/// pendant that is listening keeps producing pages and status messages, so "nothing arrived for a while"
/// alone can wait forever. These end a read, in this order:
/// - caught up: every page the pendant held when the sync began is here, by index. If its first status did not
///   say which pages those are, as many pages arrived as it said it held;
/// - idle: no page arrived for the idle time;
/// - idle: the end of the range has passed, and no missing page arrived for `missingPageWait`;
/// - timed out: a hard limit that grows with the backlog, so a sync can never hang.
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
    private let shortestLimit: TimeInterval
    /// A read slower than this is ended by the hard limit. A normal read brings more than 15 pages per second.
    static let slowestPagesPerSecond = 10.0
    /// The most pages a Pendant can hold. A wrong number in its status must not make the limit longer than these need.
    static let mostPages = 95_232
    /// The hard limit: 15 minutes, or longer for a long backlog. Every read starts at the oldest page on the pendant,
    /// so while nothing is freed a fixed limit would end every read at the same page and never reach the newest ones.
    var maximumDuration: TimeInterval {
        max(shortestLimit, Double(min(coverage.range?.count ?? targetPages ?? 0, Self.mostPages)) / Self.slowestPagesPerSecond)
    }

    init(maximumDuration: TimeInterval = 15 * 60) {
        shortestLimit = maximumDuration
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
        switch page {
        case .stored: coverage.stored(index)
        case .flagged: coverage.flagged(index)
        case .failed: coverage.arrived(index)
        }
        updateWait(at: elapsed)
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
        if elapsed >= maximumDuration { return .timedOut }
        return nil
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
