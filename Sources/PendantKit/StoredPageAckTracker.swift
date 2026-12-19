import Foundation

/// Decides how far the pendant may free its flash after a download. The pendant's
/// delete command means "everything up to and including this index", so it is only
/// safe up to the last page of an unbroken, ascending run of pages that were all
/// durably stored. A failed page stops the run there; a page that arrives out of
/// order cancels the acknowledgement entirely, since a lower page may still be on its way.
struct StoredPageAckTracker {
    private(set) var ackIndex: UInt64?
    private(set) var storedCount = 0
    private var blocked = false
    /// Why nothing can be freed, when something went wrong; for the sync status line.
    private(set) var blockReason: String?

    /// A page was durably stored. `index` is the pendant's flash page index.
    mutating func recordStored(index: UInt64?) {
        guard !blocked else { return }
        guard let index else { recordFailure(reason: "a page had no index"); return }
        if let ackIndex, index <= ackIndex {
            blocked = true
            blockReason = "a page arrived out of order (index \(index) after \(ackIndex))"
            self.ackIndex = nil
            storedCount = 0
            return
        }
        ackIndex = index
        storedCount += 1
    }

    /// An encrypted page was stored. The pendant must keep it, and everything after it, because the
    /// delete command frees every page up to an index. Earlier pages stay eligible.
    mutating func recordEncrypted() {
        if !blocked { blockReason = "a page is encrypted" }
        blocked = true
    }

    /// A stored page, judged by what it holds: encrypted audio blocks freeing, and a page that
    /// could not be read (`summary` is nil) may be encrypted, so it blocks too.
    mutating func recordStored(index: UInt64?, summary: FlashPageSummary?) {
        if let summary {
            if summary.hasEncryptedAudio { recordEncrypted() } else { recordStored(index: index) }
        } else {
            recordFailure(reason: "a page could not be read")
        }
    }

    /// A page could not be stored (or had no usable index). Everything before it
    /// stays eligible, nothing after it does.
    mutating func recordFailure(reason: String = "a page could not be stored") {
        if !blocked { blockReason = reason }
        blocked = true
    }
}
