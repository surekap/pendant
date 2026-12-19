import Foundation

/// Decides how far the pendant may free its flash after a download. The pendant's
/// delete command means "everything up to and including this index", so it is only
/// safe up to the last page of an unbroken, ascending run of pages that were all
/// durably stored and are not encrypted. A failed or encrypted page stops the run there.
/// A page that arrives out of order, or whose index is unknown, cancels the acknowledgement
/// entirely, whatever kind of page it is and even when the run is already stopped: the
/// delete command would free it, or a lower page may still be on its way.
struct StoredPageAckTracker {
    private(set) var ackIndex: UInt64?
    private(set) var storedCount = 0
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
        storedCount += 1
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
        storedCount = 0
    }
}
