import Foundation

/// Decides how far the pendant may free its flash after a download. The pendant's
/// delete command means "everything up to and including this index", so it is only
/// safe up to the last page of an unbroken, ascending run of pages that were all
/// durably stored and are not encrypted. A failed or encrypted page stops the run there.
/// A page that arrives out of order cancels the acknowledgement entirely, whatever kind of page it is and even when
/// the run is already stopped: the delete command would free it, or a lower page may still be on its way.
/// An unknown index cancels it for an encrypted or a failed page, which may be one of the pages below the limit. For a
/// page that was stored it only stops the run there: that page is on the Mac, so freeing the pages before it is safe.
/// The tracker cannot see a page that never arrived. `freeing(within:)` adds that, and is the only limit to send.
struct StoredPageAckTracker {
    private(set) var ackIndex: UInt64?
    /// The pages of the run that were not freed yet.
    private var run = IndexSet()
    var storedCount: Int { run.count }
    private var blocked = false
    /// Why nothing can be freed, when something went wrong; for the sync status line.
    private(set) var blockReason: String?

    /// A page was durably stored. `index` is the pendant's flash page index.
    mutating func recordStored(index: UInt64?) {
        guard let index else { block("a page had no index"); return }
        if let ackIndex, index <= ackIndex {
            cancel("a page arrived out of order (index \(index) after \(ackIndex))")
            return
        }
        guard !blocked else { return }
        ackIndex = index
        if let number = Int(exactly: index), number < Int.max { run.insert(number) }
    }

    /// An encrypted page was stored. The pendant must keep it, and everything after it, because the
    /// delete command frees every page up to an index. Earlier pages stay eligible, unless this page
    /// is not above the run (or has no index): then nothing can be freed.
    mutating func recordEncrypted(index: UInt64?) {
        stop(at: index, reason: "a page is encrypted")
    }

    /// A stored page, judged by what it holds: only encrypted audio blocks freeing. A page whose summary is nil
    /// (the parser rejected it, or the pendant flagged an error but sent data) is still stored with its hash,
    /// so it counts as stored.
    mutating func recordStored(index: UInt64?, summary: FlashPageSummary?) {
        if summary?.hasEncryptedAudio == true { recordEncrypted(index: index) } else { recordStored(index: index) }
    }

    /// A page could not be stored (or had no usable index). Everything before it
    /// stays eligible, nothing after it does, unless it is not above the run (or has no index).
    mutating func recordFailure(index: UInt64?, reason: String = "a page could not be stored") {
        stop(at: index, reason: reason)
    }

    /// The pendant freed its pages up to this one. What stopped the run still stops it, and a freed page that comes again
    /// is still out of order.
    mutating func drop(through index: Int) {
        guard index >= 0, index < Int.max else { return }
        run.remove(integersIn: 0...index)
    }

    /// The final limit: never above `ackIndex`, and never above what the coverage says the Mac holds.
    func freeing(within coverage: PageCoverage) -> PageFreeing {
        // The index must fit the delete command before it is lowered: one that does not has never freed anything.
        guard let ackIndex, let upper = UInt32(exactly: ackIndex), storedCount > 0 else {
            return .skip(reason: blockReason ?? "no eligible pages", firstMissing: coverage.missingOldestPage)
        }
        guard let range = coverage.range else { return .skip(reason: "the Pendant did not say which pages it holds") }
        guard let limit = coverage.safeLimit(Int(upper)), let through = UInt32(exactly: limit) else {
            return .skip(reason: Int(upper) < range.lowerBound
                ? blockReason ?? "the stored pages are older than the pages on the Pendant"
                : "the oldest page did not arrive", firstMissing: coverage.missingOldestPage)
        }
        return .free(through: through, pages: limit - range.lowerBound + 1, firstMissing: limit < Int(upper) ? limit + 1 : nil)
    }

    /// Why the pages up to `upper`, which `freeing(within:)` allowed earlier, may not be freed now. Nil when they may.
    func objection(to upper: UInt32, within coverage: PageCoverage) -> String? {
        switch freeing(within: coverage) {
        case .free(let through, _, _): through >= upper ? nil : "fewer pages may be freed than before"
        case .skip(let reason, _): reason
        }
    }

    private mutating func stop(at index: UInt64?, reason: String) {
        if let ackIndex, index.map({ $0 <= ackIndex }) ?? true { cancel(reason) } else { block(reason) }
    }

    private mutating func block(_ reason: String) {
        if !blocked { blockReason = reason }
        blocked = true
    }

    private mutating func cancel(_ reason: String) {
        block(reason)
        ackIndex = nil
        run = IndexSet()
    }
}

/// What may be freed after a read.
enum PageFreeing: Equatable {
    /// Free every page up to and including `through`. `pages` is how many of the pages on the pendant that is,
    /// so it is also the expected drop in pages in use. `firstMissing` is the page whose absence lowered the limit.
    case free(through: UInt32, pages: Int, firstMissing: Int? = nil)
    /// `firstMissing` is the oldest page on the pendant, when it is not held: then nothing can be freed.
    case skip(reason: String, firstMissing: Int? = nil)
}
