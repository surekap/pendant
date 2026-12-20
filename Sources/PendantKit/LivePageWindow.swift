import Foundation

/// Evidence from this connection only. Never rebuild it from historical indices,
/// which can refer to unrelated data after a reset. A gap starts a new run.
struct LivePageWindow {
    private(set) var records: [PendantPageRecord] = []
    private(set) var generation = 0

    mutating func reset() {
        records.removeAll()
        generation &+= 1
    }

    /// The pendant was asked to free these pages. If it did not, its next status names an older page, and the plan fails.
    mutating func drop(through index: Int) {
        records.removeAll { $0.identity.pageIndex <= index }
        generation &+= 1
    }

    mutating func append(_ record: PendantPageRecord) {
        let id = record.identity
        guard record.state != .failed, id.pageIndex >= 0, id.pageIndex <= Int(Int32.max) else {
            reset()
            return
        }
        if let previous = records.last?.identity,
           previous.deviceID != id.deviceID || previous.pageIndex + 1 != id.pageIndex {
            reset()
        }
        // Bound memory even if the pendant keeps streaming without a sync.
        if records.count >= 100_000 { reset() }
        records.append(record)
    }

    /// A fresh status can name one more index than the used count. Only the
    /// contiguous prefix we received can be acknowledged, never the extra index.
    func plan(status: PendantDeviceStatus, device: String, cleanupEnabled: Bool) -> LivePagePlan? {
        guard let first = status.oldestFlashPage, let last = status.newestFlashPage,
              let used = status.usedPages, used > 0, first >= 0, first <= last,
              last <= Int(Int32.max) else { return nil }
        if let full = status.storedRange, covers(full, device: device) {
            return LivePagePlan(verified: full, outstanding: nil)
        }
        guard cleanupEnabled, last > first, last - first == used,
              covers(first...(last - 1), device: device) else { return nil }
        return LivePagePlan(verified: first...(last - 1), outstanding: last)
    }

    func covers(_ range: ClosedRange<Int>, device: String) -> Bool {
        records.first?.identity.deviceID == device &&
        records.first?.identity.pageIndex == range.lowerBound &&
        records.last?.identity.pageIndex == range.upperBound &&
        records.count == range.count
    }
}

struct LivePagePlan: Equatable {
    let verified: ClosedRange<Int>
    let outstanding: Int?

    var acknowledgement: StoredPageAckTracker {
        var tracker = StoredPageAckTracker()
        for index in verified { tracker.recordStored(index: UInt64(index)) }
        return tracker
    }

    /// The same check by index as after a batch. It is filled from the records whose bytes were verified, not from
    /// `verified`, so a gap between the two would lower the limit.
    func coverage(of records: [PendantPageRecord]) -> PageCoverage {
        var coverage = PageCoverage()
        coverage.setRange(oldest: verified.lowerBound, newest: verified.upperBound)
        for record in records { coverage.stored(record.identity.pageIndex) }
        return coverage
    }
}
