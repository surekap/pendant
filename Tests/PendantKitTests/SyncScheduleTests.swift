import XCTest
@testable import PendantKit

final class SyncScheduleTests: XCTestCase {
    private func outcome(
        _ finish: SyncOutcome.Finish, received: Int = 0, target: Int? = nil, failures: Int = 0,
        encrypted: Int = 0, freed: Int = 0, freeing: Bool = false, missing: Int = 0,
        reachedEnd: Bool? = nil, blocked: Bool = false
    ) -> SyncOutcome {
        SyncOutcome(finish: finish, received: received, target: target, failures: failures, missing: missing,
                    encrypted: encrypted, freedPages: freed, freeingEnabled: freeing, reachedEnd: reachedEnd, oldestPageMissing: blocked)
    }

    // MARK: SyncOutcome, one test for each row of the table

    func testCaughtUp() {
        let o = outcome(.caughtUp, received: 100, target: 100)
        XCTAssertTrue(o.succeeded)
        XCTAssertNil(o.problem)
        XCTAssertEqual(o.nextDelay, 600)
    }

    func testIdleOnAnEmptyPendantSucceeds() {
        let o = outcome(.idle, received: 0, target: nil)
        XCTAssertTrue(o.succeeded)
        XCTAssertNil(o.problem)
        XCTAssertEqual(o.nextDelay, 600)
    }

    func testIdleWithNothingReceivedFromAPendantWithPagesIsAProblem() {
        let o = outcome(.idle, received: 0, target: 50)
        XCTAssertFalse(o.succeeded)
        XCTAssertEqual(o.problem, "The Pendant did not send its recordings.")
        XCTAssertEqual(o.nextDelay, 600)
    }

    func testTimedOutWhileFreeingStorageAndFreeingSomeSyncsAgainAtOnce() {
        let o = outcome(.timedOut, received: 9_000, target: 20_000, freed: 8_000, freeing: true)
        XCTAssertFalse(o.succeeded)
        XCTAssertNil(o.problem)
        XCTAssertEqual(o.nextDelay, 0)
    }

    func testTimedOutWhileFreeingStorageButFreeingNothingIsAProblem() {
        let o = outcome(.timedOut, received: 9_000, target: 20_000, freed: 0, freeing: true)
        XCTAssertFalse(o.succeeded)
        XCTAssertEqual(o.problem, "The backlog cannot finish, because no Pendant storage was freed.")
        XCTAssertEqual(o.nextDelay, 600)
    }

    func testTimedOutWithFreeingOffIsAProblem() {
        let o = outcome(.timedOut, received: 9_000, target: 20_000, freed: 0, freeing: false)
        XCTAssertFalse(o.succeeded)
        XCTAssertEqual(o.problem, "The Pendant sent its pages too slowly, so the end was not reached. They stay on the Pendant. The next sync reads them again.")
        XCTAssertEqual(o.nextDelay, 600)
    }

    func testPagesFreedWithFreeingOffNeverMeansAnImmediateRepeat() {
        XCTAssertEqual(outcome(.timedOut, freed: 5, freeing: false).nextDelay, 600)
    }

    func testFailuresAreAProblem() {
        let o = outcome(.caughtUp, received: 10, target: 10, failures: 2)
        XCTAssertFalse(o.succeeded)
        XCTAssertEqual(o.problem, "2 pages could not be saved.")
        XCTAssertEqual(o.nextDelay, 600)
    }

    func testEncryptedPagesAreAProblem() {
        let o = outcome(.caughtUp, received: 10, target: 10, encrypted: 3)
        XCTAssertFalse(o.succeeded)
        XCTAssertEqual(o.problem, "3 pages are encrypted and stay on the Pendant.")
        XCTAssertEqual(o.nextDelay, 600)
    }

    func testInterruptedIsNotASuccessAndHasNoProblemText() {
        let o = outcome(.interrupted)
        XCTAssertFalse(o.succeeded)
        XCTAssertNil(o.problem)
        XCTAssertEqual(o.nextDelay, 600)
    }

    func testOneFailedPageAndOneEncryptedPageUseTheSingularWording() {
        XCTAssertEqual(outcome(.caughtUp, failures: 1).problem, "1 page could not be saved.")
        XCTAssertEqual(outcome(.caughtUp, encrypted: 1).problem, "1 page is encrypted and stays on the Pendant.")
    }

    func testTheFirstProblemWinsInTheOrderFailuresEncryptedBacklog() {
        XCTAssertEqual(outcome(.timedOut, failures: 1, encrypted: 2).problem, "1 page could not be saved.")
        XCTAssertEqual(outcome(.timedOut, encrypted: 2).problem, "2 pages are encrypted and stay on the Pendant.")
    }

    func testVerifiedLiveSucceeds() {
        let o = outcome(.verifiedLive, received: 0, target: 12, freed: 12, freeing: true)
        XCTAssertTrue(o.succeeded)
        XCTAssertNil(o.problem)
    }

    func testIdleAfterSomePagesButNotAllIsNotASuccessAndNotAProblem() {
        let o = outcome(.idle, received: 20, target: 50)
        XCTAssertFalse(o.succeeded)
        XCTAssertNil(o.problem)
        XCTAssertEqual(o.nextDelay, 600)
    }

    func testAMissingPageIsAProblemAndNotASuccess() {
        for finish in [SyncOutcome.Finish.caughtUp, .idle] {
            let two = outcome(finish, received: 50, target: 50, missing: 2)
            XCTAssertFalse(two.succeeded)
            XCTAssertEqual(two.problem, "2 pages did not arrive. They stay on the Pendant.")
            XCTAssertEqual(two.nextDelay, 600)
            XCTAssertEqual(outcome(finish, missing: 1).problem, "1 page did not arrive. It stays on the Pendant.")
        }
    }

    func testMissingPagesComeAfterFailuresAndBeforeEncryptedPages() {
        XCTAssertEqual(outcome(.idle, failures: 1, encrypted: 1, missing: 3).problem, "1 page could not be saved.")
        XCTAssertEqual(outcome(.idle, encrypted: 1, missing: 3).problem, "3 pages did not arrive. They stay on the Pendant.")
    }

    func testMissingPagesAreNotReportedWhenTheReadDidNotReachTheEnd() {
        XCTAssertEqual(outcome(.timedOut, missing: 900).problem, "The Pendant sent its pages too slowly, so the end was not reached. They stay on the Pendant. The next sync reads them again.")
        XCTAssertNil(outcome(.interrupted, missing: 900).problem)
        XCTAssertEqual(outcome(.timedOut, encrypted: 1, missing: 900).problem, "1 page is encrypted and stays on the Pendant.")
    }

    // MARK: A completed read

    func testAReadWithALostPageIsCompletedButNotASuccess() {
        let lost = outcome(.idle, received: 4, target: 5, missing: 1, reachedEnd: true)
        XCTAssertTrue(lost.completedRead)
        XCTAssertFalse(lost.succeeded)
        XCTAssertTrue(outcome(.caughtUp, received: 5, target: 5, encrypted: 1).completedRead)
        XCTAssertTrue(outcome(.verifiedLive, target: 5).completedRead)
    }

    func testAnIdleReadThatDidNotGetToTheEndIsNotCompleted() {
        // The count alone would say yes: old pages can fill it.
        XCTAssertFalse(outcome(.idle, received: 9, target: 5, missing: 2, reachedEnd: false).completedRead)
    }

    func testWithNoKnownRangeTheCountDecidesWhetherAnIdleReadIsCompleted() {
        XCTAssertTrue(outcome(.idle, received: 0, target: nil).completedRead, "an empty Pendant")
        XCTAssertTrue(outcome(.idle, received: 5, target: 5, encrypted: 1).completedRead)
        XCTAssertFalse(outcome(.idle, received: 4, target: 5).completedRead)
    }

    func testAFailureATimeLimitOrALostLinkIsNeverACompletedRead() {
        for finish in [SyncOutcome.Finish.caughtUp, .idle, .verifiedLive] {
            XCTAssertFalse(outcome(finish, received: 5, target: 5, failures: 1, reachedEnd: true).completedRead)
        }
        XCTAssertFalse(outcome(.timedOut, received: 5, target: 5, reachedEnd: true).completedRead)
        XCTAssertFalse(outcome(.interrupted, received: 5, target: 5, reachedEnd: true).completedRead)
    }

    func testTheEndOfTheReadCarriesOver() {
        XCTAssertTrue(end("idle", batchTarget: 5, pages: 4, missing: 1, reachedEnd: true).completedRead)
        XCTAssertFalse(end("idle", batchTarget: 5, pages: 5, missing: 1, reachedEnd: false).completedRead)
        XCTAssertFalse(end("idle", batchTarget: 5, pages: 4, status: false, missing: 1, reachedEnd: true).completedRead)
    }

    func testTheProblemSaysWhenAMissingOldestPageStopsTheFreeing() {
        XCTAssertEqual(end("idle", freeing: true, missing: 2, reachedEnd: true, blocked: true).problem,
                       "2 pages did not arrive. They stay on the Pendant. Storage cannot be freed.")
        XCTAssertEqual(outcome(.idle, freeing: true, missing: 1, blocked: true).problem,
                       "1 page did not arrive. It stays on the Pendant. Storage cannot be freed.")
        XCTAssertEqual(outcome(.idle, freeing: false, missing: 1, blocked: true).problem,
                       "1 page did not arrive. It stays on the Pendant.", "nobody asked to free anything")
        XCTAssertEqual(outcome(.idle, freeing: true, missing: 1).problem, "1 page did not arrive. It stays on the Pendant.")
    }

    func testFinishFromTheSyncReport() {
        XCTAssertEqual(SyncOutcome.Finish(reportFinish: "caughtUp"), .caughtUp)
        XCTAssertEqual(SyncOutcome.Finish(reportFinish: "idle"), .idle)
        XCTAssertEqual(SyncOutcome.Finish(reportFinish: "timedOut"), .timedOut)
        XCTAssertEqual(SyncOutcome.Finish(reportFinish: "verifiedLive"), .verifiedLive)
        XCTAssertEqual(SyncOutcome.Finish(reportFinish: "disconnected"), .interrupted)
        XCTAssertEqual(SyncOutcome.Finish(reportFinish: "cancelled"), .interrupted)
        XCTAssertEqual(SyncOutcome.Finish(reportFinish: "anything else"), .interrupted)
    }

    // MARK: From the end of a read to an outcome

    private func end(
        _ finish: String, needed: Bool = true, ran: Bool = true, batchTarget: Int? = nil, planTarget: Int? = nil,
        pages: Int = 0, status: Bool = true, failures: Int = 0, encrypted: Int = 0, freed: Int = 0, freeing: Bool = false, missing: Int = 0,
        reachedEnd: Bool? = nil, blocked: Bool = false, during: Int = 0
    ) -> SyncOutcome {
        SyncOutcome(SyncReadEnd(
            reportFinish: finish, batchNeeded: needed, batchRan: ran, batchTarget: batchTarget, planTarget: planTarget,
            pagesReceived: pages, statusArrived: status, failures: failures, missing: missing, encrypted: encrypted,
            freedPages: freed, freeingEnabled: freeing, reachedEnd: reachedEnd, oldestPageMissing: blocked, freedDuringRead: during))
    }

    func testAReadThatFreedPagesAndMissesOthersIsNotComplete() {
        // The pendant stopped its backlog after a checkpoint, and then a page came that it recorded meanwhile.
        func read(missing: Int, during: Int) -> SyncOutcome {
            end("idle", batchTarget: 10_000, pages: 101, freed: 100, freeing: true, missing: missing, reachedEnd: true, during: during)
        }
        XCTAssertFalse(read(missing: 9_880, during: 100).completedRead)
        XCTAssertTrue(read(missing: 0, during: 100).completedRead)
        XCTAssertTrue(read(missing: 1, during: 0).completedRead, "a lost page, and pages freed only at the end")
    }

    func testAnIdleReadWithAStatusAndNoPagesIsAnEmptyPendant() {
        let o = end("idle", pages: 0, status: true)
        XCTAssertEqual(o.finish, .idle)
        XCTAssertTrue(o.succeeded)
    }

    func testAnIdleReadWithNoStatusIsNeverASuccess() {
        // No status means nobody knows how many pages the pendant holds, whether or not some pages arrived.
        XCTAssertEqual(end("idle", pages: 0, status: false).finish, .interrupted)
        let some = end("idle", pages: 7, status: false)
        XCTAssertEqual(some.finish, .interrupted)
        XCTAssertFalse(some.succeeded)
    }

    func testABatchThatRanUsesOnlyItsOwnTargetEvenWhenThereIsNone() {
        // After the verified pages were freed the pendant can report no pages in use: that is not "no batch".
        let o = end("idle", batchTarget: nil, planTarget: 12, pages: 0, status: true, freed: 12, freeing: true)
        XCTAssertNil(o.target)
        XCTAssertTrue(o.succeeded)
        XCTAssertEqual(end("caughtUp", batchTarget: 5, planTarget: 12, pages: 5).target, 5)
    }

    func testWithNoBatchThePlansCountIsTheTarget() {
        let o = end("verifiedLive", needed: false, ran: false, planTarget: 12, freed: 12, freeing: true)
        XCTAssertEqual(o.finish, .verifiedLive)
        XCTAssertEqual(o.target, 12)
        XCTAssertTrue(o.succeeded)
    }

    func testAPlanWhoseOutstandingPageWasNotReadBecauseTheLinkDroppedIsInterrupted() {
        let o = end("verifiedLive", needed: true, ran: false, planTarget: 12)
        XCTAssertEqual(o.finish, .interrupted)
        XCTAssertFalse(o.succeeded)
    }

    func testACancelledOrDisconnectedReadIsInterrupted() {
        XCTAssertEqual(end("cancelled", needed: false, ran: false, planTarget: 3).finish, .interrupted)
        XCTAssertEqual(end("disconnected", pages: 4).finish, .interrupted)
    }

    func testTheMissingPagesCarryOverExceptForAVerifiedPlan() {
        let o = end("idle", batchTarget: 5, pages: 5, missing: 1)
        XCTAssertEqual(o.missing, 1)
        XCTAssertEqual(o.target, 5, "the target stays the number of pages in use")
        XCTAssertFalse(o.succeeded)
        XCTAssertEqual(end("verifiedLive", needed: false, ran: false, planTarget: 12, missing: 4).missing, 0)
    }

    func testTheCountsAndTheFreeingSettingCarryOver() {
        let o = end("timedOut", batchTarget: 900, pages: 400, failures: 1, encrypted: 2, freed: 300, freeing: true)
        XCTAssertEqual(o, SyncOutcome(finish: .timedOut, received: 400, target: 900, failures: 1, missing: 0, encrypted: 2,
                                      freedPages: 300, freeingEnabled: true, reachedEnd: nil, oldestPageMissing: false))
    }

    // MARK: What the loop does next

    func testARealSyncSetsTheDelayFromItsOutcome() {
        let backlog = outcome(.timedOut, freed: 1, freeing: true)
        XCTAssertEqual(SyncAttempt.completed(backlog, imported: 1, importFailed: false).nextDelay, 0)
        XCTAssertEqual(SyncAttempt.completed(outcome(.caughtUp), imported: 0, importFailed: false).nextDelay, 600)
    }

    func testAFailedImportNeverCausesAnImmediateRepeat() {
        let backlog = outcome(.timedOut, freed: 1, freeing: true)
        XCTAssertEqual(SyncAttempt.completed(backlog, imported: 0, importFailed: true).nextDelay, 600)
    }

    func testASkippedSyncWaitsTheNormalDelayAndAHeldOneWaitsAMinute() {
        XCTAssertEqual(SyncAttempt.skipped.nextDelay, 600)
        XCTAssertEqual(SyncAttempt.held.nextDelay, 60)
    }

    func testOnlyACleanSyncWithACleanImportCountsAsASuccess() {
        let good = outcome(.caughtUp, received: 3, target: 3)
        XCTAssertTrue(SyncAttempt.completed(good, imported: 2, importFailed: false).isSuccess)
        XCTAssertFalse(SyncAttempt.completed(good, imported: 2, importFailed: true).isSuccess)
        XCTAssertFalse(SyncAttempt.completed(outcome(.caughtUp, failures: 1), imported: 0, importFailed: false).isSuccess)
        XCTAssertFalse(SyncAttempt.skipped.isSuccess)
        XCTAssertFalse(SyncAttempt.held.isSuccess)
    }

    func testOnlyAnImportWithoutAnErrorUpdatesTheImportedCount() {
        let good = outcome(.caughtUp)
        XCTAssertEqual(SyncAttempt.completed(good, imported: 4, importFailed: false).completedImportCount, 4)
        XCTAssertNil(SyncAttempt.completed(good, imported: 4, importFailed: true).completedImportCount)
        XCTAssertNil(SyncAttempt.skipped.completedImportCount)
    }

    // MARK: Holding the app awake enough for timers

    @MainActor
    func testTheActivityIsBegunOnceAndEndedOnce() {
        var begun = 0
        var ended = 0
        let hold = BackgroundActivityHold(begin: { begun += 1; return NSObject() }, end: { _ in ended += 1 })
        hold.setHolding(false)
        XCTAssertEqual(ended, 0)
        hold.setHolding(true)
        hold.setHolding(true)
        XCTAssertEqual(begun, 1)
        XCTAssertTrue(hold.isHolding)
        hold.setHolding(false)
        hold.setHolding(false)
        XCTAssertEqual(ended, 1)
        XCTAssertFalse(hold.isHolding)
        hold.setHolding(true)
        XCTAssertEqual(begun, 2)
    }
}
