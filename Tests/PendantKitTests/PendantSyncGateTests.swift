import XCTest
@testable import PendantKit

final class PendantSyncGateTests: XCTestCase {
    func testFinishesWhenAsManyPagesArriveAsThePendantHeld() {
        var gate = PendantSyncGate()
        XCTAssertNil(gate.finish(pagesReceived: 0, elapsed: 1, isIdle: false, unhandled: 0))
        gate.noteStatus(usedPages: 100)
        XCTAssertNil(gate.finish(pagesReceived: 99, elapsed: 5, isIdle: false, unhandled: 0))
        // A listening pendant keeps sending pages and never goes quiet: the target still ends the sync.
        XCTAssertEqual(gate.finish(pagesReceived: 100, elapsed: 6, isIdle: false, unhandled: 0), .caughtUp)
    }

    func testLaterStatusCountsDoNotMoveTheTarget() {
        var gate = PendantSyncGate()
        gate.noteStatus(usedPages: 100)
        gate.noteStatus(usedPages: 250) // pages written live while syncing
        XCTAssertEqual(gate.targetPages, 100)
    }

    func testIdleEndsASyncWithoutATarget() {
        let gate = PendantSyncGate()
        XCTAssertEqual(gate.finish(pagesReceived: 7, elapsed: 4, isIdle: true, unhandled: 0), .idle)
    }

    func testAnEmptyOrUnknownStatusSetsNoTarget() {
        var gate = PendantSyncGate()
        gate.noteStatus(usedPages: nil)
        gate.noteStatus(usedPages: 0)
        XCTAssertNil(gate.targetPages)
        XCTAssertNil(gate.finish(pagesReceived: 0, elapsed: 2, isIdle: false, unhandled: 0))
    }

    func testAHardLimitStopsASyncThatNeverGoesQuiet() {
        var gate = PendantSyncGate()
        gate.noteStatus(usedPages: 100)
        XCTAssertNil(gate.finish(pagesReceived: 50, elapsed: 899, isIdle: false, unhandled: 0))
        XCTAssertEqual(gate.finish(pagesReceived: 50, elapsed: 900, isIdle: false, unhandled: 0), .timedOut)
    }

    func testTheHardLimitGrowsWithTheBacklog() {
        // Every read starts at the oldest page, so a fixed limit would never get past the same page.
        var gate = PendantSyncGate()
        gate.noteStatus(usedPages: 95_232, range: 1_000...96_231)
        XCTAssertEqual(gate.maximumDuration, 9_523.2, accuracy: 0.01)
        XCTAssertNil(gate.finish(pagesReceived: 50_000, elapsed: 9_523, isIdle: false, unhandled: 0))
        XCTAssertEqual(gate.finish(pagesReceived: 50_000, elapsed: 9_524, isIdle: false, unhandled: 0), .timedOut)
        XCTAssertEqual(gate.finish(pagesReceived: 0, elapsed: 5, isIdle: true, unhandled: 0), .idle, "a read in which nothing arrives still ends")
        var count = PendantSyncGate() // the Pendant did not say which pages it holds
        count.noteStatus(usedPages: 20_000)
        XCTAssertEqual(count.maximumDuration, 2_000)
        // A Pendant cannot hold more pages than this. A status with a wrong number must not make a sync last for days.
        var wrong = PendantSyncGate()
        wrong.noteStatus(usedPages: 4_000_000_000, range: 0...3_999_999_999)
        XCTAssertEqual(wrong.maximumDuration, 9_523.2, accuracy: 0.01)
        XCTAssertEqual(PendantSyncGate(maximumDuration: 20_000).maximumDuration, 20_000)
    }

    // MARK: With a known range

    private func gate(_ range: ClosedRange<Int> = 5...9, maximumDuration: TimeInterval = 900) -> PendantSyncGate {
        var gate = PendantSyncGate(maximumDuration: maximumDuration)
        gate.noteStatus(usedPages: range.count, range: range)
        return gate
    }

    private func store(_ pages: [Int], in gate: inout PendantSyncGate, at elapsed: TimeInterval) {
        pages.forEach { gate.notePage(.stored, index: $0, at: elapsed) }
    }

    func testANormalSyncIsCaughtUpAtOnce() {
        // The numbers of a real sync: oldest 1347500, newest 1347714, 214 pages in use.
        let status = PendantDeviceStatus(totalPages: 2_000, freePages: 1_786, oldestFlashPage: 1_347_500, newestFlashPage: 1_347_714)
        var gate = PendantSyncGate()
        gate.noteStatus(usedPages: status.usedPages, range: status.heldPages)
        store(Array(1_347_500...1_347_712), in: &gate, at: 14)
        XCTAssertNil(gate.finish(pagesReceived: 213, elapsed: 14, isIdle: false, unhandled: 0))
        store([1_347_713], in: &gate, at: 14.1)
        XCTAssertEqual(gate.finish(pagesReceived: 214, elapsed: 14.1, isIdle: false, unhandled: 0), .caughtUp)
        XCTAssertTrue(gate.coverage.missing.isEmpty)
        // One more page that was written during the sync changes nothing.
        store([1_347_714], in: &gate, at: 14.2)
        XCTAssertEqual(gate.finish(pagesReceived: 215, elapsed: 14.2, isIdle: false, unhandled: 0), .caughtUp)
        XCTAssertTrue(gate.coverage.missing.isEmpty)
    }

    func testTheCountDoesNotEndASyncWithALostPage() {
        var gate = gate()
        store([5, 7, 8, 9, 10], in: &gate, at: 1)
        XCTAssertNil(gate.finish(pagesReceived: 5, elapsed: 1, isIdle: false, unhandled: 0))
        XCTAssertEqual(Array(gate.coverage.missing), [6])
    }

    func testAPendantThatKeepsSendingEndsFiveSecondsAfterTheEndOfTheRange() {
        var gate = gate()
        store([5, 7, 8], in: &gate, at: 1)
        XCTAssertNil(gate.finish(pagesReceived: 3, elapsed: 60, isIdle: false, unhandled: 0), "the end has not arrived, so there is no wait")
        store([9], in: &gate, at: 100)
        for second in 101...104 { store([second], in: &gate, at: Double(second)) } // new pages do not extend the wait
        XCTAssertNil(gate.finish(pagesReceived: 8, elapsed: 104.9, isIdle: false, unhandled: 0))
        XCTAssertEqual(gate.finish(pagesReceived: 8, elapsed: 105, isIdle: false, unhandled: 0), .idle)
    }

    func testTheWaitAlsoStartsWhenTheLastPageItselfIsLostOrFails() {
        var lost = gate()
        store([5, 6, 7, 8, 10], in: &lost, at: 2)
        XCTAssertNil(lost.finish(pagesReceived: 5, elapsed: 6.9, isIdle: false, unhandled: 0))
        XCTAssertEqual(lost.finish(pagesReceived: 5, elapsed: 7, isIdle: false, unhandled: 0), .idle)
        var failed = gate()
        store([5, 6, 7, 8], in: &failed, at: 2)
        failed.notePage(.failed, index: 9, at: 2)
        XCTAssertEqual(Array(failed.coverage.missing), [9])
        XCTAssertEqual(failed.finish(pagesReceived: 4, elapsed: 7, isIdle: false, unhandled: 0), .idle)
    }

    func testAMissingPageThatArrivesDuringTheWaitEndsTheSyncAtOnce() {
        var gate = gate()
        store([5, 7, 8, 9], in: &gate, at: 1)
        store([6], in: &gate, at: 3)
        XCTAssertEqual(gate.finish(pagesReceived: 5, elapsed: 3, isIdle: false, unhandled: 0), .caughtUp)
    }

    func testANewPageBeforeTheBacklogDoesNotCutTheBacklogShort() {
        // A Pendant that records can send a new page first. The backlog takes longer than the wait.
        var gate = gate(100...399)
        store([400], in: &gate, at: 0)
        for (offset, page) in (100...399).enumerated() {
            let now = Double(offset + 1) / 15
            XCTAssertNil(gate.finish(pagesReceived: offset + 1, elapsed: now, isIdle: false, unhandled: 0))
            store([page], in: &gate, at: now)
        }
        XCTAssertEqual(gate.finish(pagesReceived: 301, elapsed: 20, isIdle: false, unhandled: 0), .caughtUp)
    }

    func testPagesBeforeTheFirstStatusCountTowardsTheRangeAndTheWait() {
        var early = PendantSyncGate()
        store([5, 6, 7, 8, 9], in: &early, at: 1)
        XCTAssertNil(early.finish(pagesReceived: 5, elapsed: 1, isIdle: false, unhandled: 0))
        early.noteStatus(usedPages: 5, range: 5...9, at: 2)
        XCTAssertEqual(early.finish(pagesReceived: 5, elapsed: 2, isIdle: false, unhandled: 0), .caughtUp)
        var lost = PendantSyncGate()
        store([5, 7, 8, 9], in: &lost, at: 1)
        lost.noteStatus(usedPages: 5, range: 5...9, at: 20)
        XCTAssertNil(lost.finish(pagesReceived: 4, elapsed: 24.9, isIdle: false, unhandled: 0))
        XCTAssertEqual(lost.finish(pagesReceived: 4, elapsed: 25, isIdle: false, unhandled: 0), .idle)
    }

    func testTheFirstStatusDecidesTheRange() {
        var later = gate()
        later.noteStatus(usedPages: 6, range: 5...10)
        store([5, 6, 7, 8, 9], in: &later, at: 1)
        XCTAssertEqual(later.finish(pagesReceived: 5, elapsed: 1, isIdle: false, unhandled: 0), .caughtUp)
        // The first status had numbers that do not fit: the count ends the sync, as before, and no range is known.
        var unknown = PendantSyncGate()
        unknown.noteStatus(usedPages: 5, range: nil)
        unknown.noteStatus(usedPages: 6, range: 5...10)
        store([5, 7, 8, 9, 10], in: &unknown, at: 1)
        XCTAssertEqual(unknown.finish(pagesReceived: 5, elapsed: 1, isIdle: false, unhandled: 0), .caughtUp)
        XCTAssertNil(unknown.coverage.safeLimit(10))
        XCTAssertTrue(unknown.coverage.missing.isEmpty)
    }

    func testAnEmptyFirstStatusDecidesThatNoRangeIsKnown() {
        // An empty Pendant writes a page during the read. As before, the count ends the sync.
        var empty = PendantSyncGate()
        empty.noteStatus(usedPages: 0, range: nil)
        XCTAssertNil(empty.targetPages)
        XCTAssertNil(empty.finish(pagesReceived: 0, elapsed: 1, isIdle: false, unhandled: 0))
        XCTAssertEqual(empty.finish(pagesReceived: 0, elapsed: 3, isIdle: true, unhandled: 0), .idle)
        empty.noteStatus(usedPages: 2, range: 5...6)
        XCTAssertEqual(empty.targetPages, 2)
        XCTAssertNil(empty.coverage.range)
        XCTAssertTrue(empty.coverage.missing.isEmpty)
        store([5, 6], in: &empty, at: 4)
        XCTAssertNil(empty.coverage.safeLimit(6))
        XCTAssertEqual(empty.finish(pagesReceived: 2, elapsed: 4, isIdle: false, unhandled: 0), .caughtUp)
    }

    func testAStatusWithoutACountDecidesNothing() {
        var gate = PendantSyncGate()
        gate.noteStatus(usedPages: nil, range: nil)
        gate.noteStatus(usedPages: 5, range: 5...9)
        XCTAssertEqual(gate.coverage.range, 5...9)
    }

    func testAReadDoesNotEndWhileReceivedPagesAreStillBeingHandled() {
        // One slow write: quiet for the idle timer, and longer than the wait, but pages are in hand.
        var slow = gate(maximumDuration: 60)
        store([5, 7, 8, 9], in: &slow, at: 1)
        XCTAssertNil(slow.finish(pagesReceived: 4, elapsed: 4, isIdle: true, unhandled: 1))
        XCTAssertNil(slow.finish(pagesReceived: 4, elapsed: 30, isIdle: false, unhandled: 1))
        XCTAssertEqual(slow.finish(pagesReceived: 4, elapsed: 60, isIdle: true, unhandled: 1), .timedOut, "the hard limit still applies")
        XCTAssertEqual(slow.finish(pagesReceived: 4, elapsed: 30, isIdle: false, unhandled: 0), .idle)
        // The page in hand was the missing one.
        store([6], in: &slow, at: 31)
        XCTAssertEqual(slow.finish(pagesReceived: 5, elapsed: 31, isIdle: false, unhandled: 3), .caughtUp)
    }

    func testTheOrderOfTheRulesWhenTheyMeet() {
        // Complete wins over everything.
        var complete = gate(maximumDuration: 10)
        store([5, 6, 7, 8, 9], in: &complete, at: 1)
        XCTAssertEqual(complete.finish(pagesReceived: 5, elapsed: 10, isIdle: true, unhandled: 0), .caughtUp)
        // Quiet ends the sync at once, also during the wait.
        var waiting = gate(maximumDuration: 10)
        store([5, 7, 8, 9], in: &waiting, at: 5)
        XCTAssertEqual(waiting.finish(pagesReceived: 4, elapsed: 6, isIdle: true, unhandled: 0), .idle)
        // The wait is over at the same moment as the time limit: the backlog was sent, so it is not too long.
        XCTAssertEqual(waiting.finish(pagesReceived: 4, elapsed: 10, isIdle: false, unhandled: 0), .idle)
        // The time limit comes first: it is a hard limit, also during the wait.
        var late = gate(maximumDuration: 10)
        store([5, 7, 8, 9], in: &late, at: 8)
        XCTAssertNil(late.finish(pagesReceived: 4, elapsed: 9.9, isIdle: false, unhandled: 0))
        XCTAssertEqual(late.finish(pagesReceived: 4, elapsed: 10, isIdle: false, unhandled: 0), .timedOut)
    }

    func testArrivalRateAndStorageDelayAreIndependent() throws {
        var metrics = PendantTransferMetrics()
        XCTAssertNil(metrics.averageIngestMilliseconds)
        metrics.record(received: 10, stored: 10.02)
        XCTAssertNil(metrics.pagesPerSecond)
        metrics.record(received: 10.1, stored: 10.14)
        metrics.record(received: 10.2, stored: 10.26)
        XCTAssertEqual(try XCTUnwrap(metrics.pagesPerSecond), 10, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(metrics.averageIngestMilliseconds), 40, accuracy: 0.001)
    }
}
