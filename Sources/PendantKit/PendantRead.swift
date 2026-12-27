import Foundation

/// The state of one read from the pendant: which pages arrived, and which of them may be freed. The client gives it every
/// page, in the order in which they arrived, and decides nothing itself.
///
/// The pendant can still send an older read when a new one is asked for. So the state for freeing starts again, one time,
/// when the oldest page arrives for the first time. What came before that does not count: those pages come again. After
/// that, a page that is not above the last one stops the freeing for this read.
/// It is never replaced during a read: it remembers why something may not be freed.
struct PendantRead {
    private(set) var gate = PendantSyncGate()
    private(set) var tracker = StoredPageAckTracker()
    private(set) var pages = PagesOfRead()
    /// False for a read after the pages were freed already: it brings pages, and frees nothing.
    private var countsForFreeing = true
    /// Something that makes every number of this read doubtful. The start at the oldest page does not end it.
    private var forbidden: String?

    /// The oldest page may still start the state again.
    private var waitsForOldest = true
    private var lastArrived: Int?
    /// The pages that arrived before the range was known. The rules of `StoredPageAckTracker` alone apply to them.
    private var beforeRange = IndexSet()
    private var starts = 0
    /// No page came out of order since the oldest one, and all data could be read.
    private(set) var isInOrder = true

    var coverage: PageCoverage { gate.coverage }

    // MARK: Before the read

    /// The pages of `plan` were verified on the disk, so no read is needed for them.
    mutating func use(_ plan: LivePagePlan, records: [PendantPageRecord]) {
        tracker = plan.acknowledgement
        pages = PagesOfRead(records)
        if let forbidden { tracker.recordFailure(index: nil, reason: forbidden) }
    }

    /// The pendant is asked for its pages now.
    mutating func begin(countsForFreeing: Bool) {
        gate = PendantSyncGate()
        self.countsForFreeing = countsForFreeing
        (waitsForOldest, lastArrived, beforeRange) = (true, nil, IndexSet())
        if !countsForFreeing { forbidFreeing("the pages of this read do not count for freeing") }
    }

    // MARK: What arrives

    mutating func noteStatus(usedPages: Int?, range: ClosedRange<Int>?, at elapsed: TimeInterval) {
        let wasKnown = coverage.range != nil
        gate.noteStatus(usedPages: usedPages, range: range, at: elapsed)
        guard !wasKnown, let oldest = coverage.range?.lowerBound else { return }
        if beforeRange.contains(oldest) { waitsForOldest = false }
        beforeRange = IndexSet()
    }

    mutating func stored(_ ingestion: PendantPageIngestion, at elapsed: TimeInterval) {
        // protobuf3 leaves a 0 off the wire, so the pendant's very first page has no index field; the ingestor reads it as 0 too.
        let number = ingestion.storageBuffer.pageIndex ?? 0
        if let index = Int(exactly: number) {
            arrives(index, at: elapsed)
            gate.notePage(.stored, index: index, at: elapsed)
        }
        guard countsForFreeing else { return }
        pages.note(ingestion)
        tracker.recordStored(index: number, summary: ingestion.summary)
    }

    /// The pendant could not read this page. Call this at once, and `flagged` with its result after the look for a stored
    /// copy: that look takes time, and later pages must not overtake this one.
    mutating func flaggedArrives(_ index: Int, at elapsed: TimeInterval) -> Int {
        arrives(index, at: elapsed)
        return starts
    }

    /// `copy` is what an earlier read stored. It is ignored when the state started again meanwhile.
    mutating func flagged(_ index: Int, copy: PendantPageRecord?, arrival: Int, at elapsed: TimeInterval) {
        guard arrival == starts else { return }
        gate.notePage(.flagged, index: index, at: elapsed)
        if countsForFreeing, let copy { pages.noteCopy(copy) }
    }

    /// A page of this read could not be stored.
    mutating func failed(_ failure: PageStoreFailure, at elapsed: TimeInterval) {
        if let index = failure.index.flatMap(Int.init(exactly:)) {
            arrives(index, at: elapsed)
            gate.notePage(.failed, index: index, at: elapsed)
        }
        failedOutside(failure)
    }

    /// A page that is not one of the read could not be stored, for example just before it.
    mutating func failedOutside(_ failure: PageStoreFailure) {
        tracker.recordFailure(failure)
        // The page comes again when the oldest page starts the state again, but a doubtful number stays doubtful.
        if failure.isCollision || failure.index.flatMap(UInt32.init(exactly:)) == nil {
            forbidFreeing(tracker.blockReason ?? "a page could not be stored")
        }
    }

    /// It may have been part of any page.
    mutating func unreadableData() { forbidFreeing("received data could not be read") }

    /// Nothing more may be freed in this read, whatever arrives.
    mutating func forbidFreeing(_ reason: String) {
        if forbidden == nil { forbidden = reason }
        isInOrder = false
        tracker.recordFailure(index: nil, reason: reason)
    }

    /// The pendant showed that it freed exactly its pages up to this one. Every part of the state forgets them, or none.
    mutating func drop(through index: Int) {
        guard coverage.canDrop(through: index) else { return }
        // The next page is the oldest one now, but it does not start the state again.
        waitsForOldest = false
        gate.drop(through: index)
        tracker.drop(through: index)
        pages.drop(through: index)
    }

    mutating func checkpointEnded(at elapsed: TimeInterval) { gate.checkpointEnded(at: elapsed) }

    func finish(pagesReceived: Int, elapsed: TimeInterval, isIdle: Bool, unhandled: Int) -> PendantSyncGate.Finish? {
        gate.finish(pagesReceived: pagesReceived, elapsed: elapsed, isIdle: isIdle, unhandled: unhandled)
    }

    // MARK: The order

    private mutating func arrives(_ index: Int, at elapsed: TimeInterval) {
        if coverage.range == nil, (0...Int(Int32.max)).contains(index) { beforeRange.insert(index) }
        if waitsForOldest, index == coverage.range?.lowerBound {
            waitsForOldest = false
            starts += 1
            gate.startAgain(at: elapsed)
            (tracker, pages) = (StoredPageAckTracker(), PagesOfRead())
            isInOrder = forbidden == nil
            if let forbidden { tracker.recordFailure(index: nil, reason: forbidden) }
        } else if let lastArrived, index <= lastArrived {
            tracker.recordFailure(index: nil, reason: "a page arrived out of order (index \(index) after \(lastArrived))")
            isInOrder = false
            return
        }
        lastArrived = index
    }
}
