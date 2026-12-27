import XCTest
@testable import PendantKit

final class StoredPageAckTrackerTests: XCTestCase {
    func testAcknowledgesUpToTheLastPageOfAnAscendingRun() {
        var tracker = StoredPageAckTracker()
        [3, 4, 5, 9].forEach { tracker.recordStored(index: UInt64($0)) }
        XCTAssertEqual(tracker.ackIndex, 9)
        XCTAssertEqual(tracker.storedCount, 4)
    }

    func testAFailedPageStopsTheRunButKeepsEarlierPages() {
        var tracker = StoredPageAckTracker()
        tracker.recordStored(index: 1)
        tracker.recordStored(index: 2)
        tracker.recordFailure(index: 3)
        tracker.recordStored(index: 4)
        XCTAssertEqual(tracker.ackIndex, 2, "page 3 arrived after a failure, so it must stay on the pendant")
        XCTAssertEqual(tracker.storedCount, 2)
    }

    func testAPageOutOfOrderCancelsEverythingBecauseALowerPageMayStillBeComing() {
        var tracker = StoredPageAckTracker()
        tracker.recordStored(index: 5)
        tracker.recordStored(index: 9)
        tracker.recordStored(index: 6)
        tracker.recordStored(index: 10)
        XCTAssertNil(tracker.ackIndex)
        XCTAssertEqual(tracker.storedCount, 0)
    }

    func testARepeatedIndexIsTreatedAsOutOfOrder() {
        var tracker = StoredPageAckTracker()
        tracker.recordStored(index: 4)
        tracker.recordStored(index: 4)
        XCTAssertNil(tracker.ackIndex)
    }

    func testAPageWithoutAnIndexIsAFailure() {
        var tracker = StoredPageAckTracker()
        tracker.recordStored(index: 1)
        tracker.recordStored(index: nil)
        tracker.recordStored(index: 2)
        XCTAssertEqual(tracker.ackIndex, 1)
    }

    func testNothingStoredMeansNothingToAcknowledge() {
        XCTAssertNil(StoredPageAckTracker().ackIndex)
    }

    func testAnEncryptedPageStopsFreeingButKeepsEarlierPages() {
        var tracker = StoredPageAckTracker()
        tracker.recordStored(index: 1)
        tracker.recordEncrypted(index: 2)
        tracker.recordStored(index: 3)
        XCTAssertEqual(tracker.ackIndex, 1)
        XCTAssertEqual(tracker.storedCount, 1)
        XCTAssertEqual(tracker.blockReason, "a page is encrypted")
    }

    func testAnEncryptedFirstPageFreesNothing() {
        var tracker = StoredPageAckTracker()
        tracker.recordEncrypted(index: 1)
        tracker.recordStored(index: 2)
        XCTAssertNil(tracker.ackIndex)
        XCTAssertEqual(tracker.storedCount, 0)
    }

    func testAPageOutOfOrderAfterAnEncryptedPageStillFreesNothingLater() {
        var tracker = StoredPageAckTracker()
        tracker.recordStored(index: 5)
        tracker.recordEncrypted(index: 6)
        tracker.recordStored(index: 2)
        XCTAssertNil(tracker.ackIndex, "page 2 arrived late, so it may not be freed")
    }

    func testRecordingAPageSummaryDecidesByWhatItHolds() throws {
        let plain = FlashPageSummary(timestamp: 1, bootUptime: nil, chunks: [])
        let encrypted = FlashPageSummary(timestamp: 1, bootUptime: nil, chunks: [
            FlashPageChunk(timeOffset: nil, audioData: FlashPageAudio(
                pcmOmni: nil, pcmDirectional: nil, pcmBeamforming: nil, codecBeamforming: nil,
                codecManualBeamforming: nil, pcmManualBeamforming: nil, didStartRecording: nil, didStopRecording: nil,
                codecType: nil, numFrames: nil, degreeArrival: nil, hasEncryptedCodecPayload: true))
        ])
        var tracker = StoredPageAckTracker()
        tracker.recordStored(index: 1, summary: plain)
        tracker.recordStored(index: 2, summary: encrypted)
        tracker.recordStored(index: 3, summary: plain)
        XCTAssertEqual(tracker.ackIndex, 1)

        var unread = StoredPageAckTracker()
        unread.recordStored(index: 1, summary: plain)
        unread.recordStored(index: 2, summary: nil)
        XCTAssertEqual(unread.ackIndex, 2, "a stored page that could not be parsed does not block")
        unread.recordStored(index: 3, summary: encrypted)
        unread.recordStored(index: 4, summary: nil)
        XCTAssertEqual(unread.ackIndex, 2, "an encrypted page after it blocks everything from there")
        XCTAssertEqual(unread.blockReason, "a page is encrypted")
    }

    func testAnEncryptedPageOutOfOrderCancelsTheAcknowledgement() {
        var tracker = StoredPageAckTracker()
        [5, 9].forEach { tracker.recordStored(index: UInt64($0)) }
        tracker.recordEncrypted(index: 6)
        XCTAssertNil(tracker.ackIndex)
        XCTAssertEqual(tracker.storedCount, 0)
    }

    func testALateEncryptedPageAfterAnEncryptedPageCancelsTheAcknowledgement() {
        var tracker = StoredPageAckTracker()
        tracker.recordStored(index: 5)
        tracker.recordEncrypted(index: 6)
        tracker.recordEncrypted(index: 2)
        XCTAssertNil(tracker.ackIndex)
        XCTAssertEqual(tracker.blockReason, "a page is encrypted", "the first reason is kept")
    }

    func testAnEncryptedPageWithAnUnknownIndexCancelsTheAcknowledgement() {
        var tracker = StoredPageAckTracker()
        tracker.recordStored(index: 5)
        tracker.recordEncrypted(index: nil)
        XCTAssertNil(tracker.ackIndex)
    }

    func testAFailedPageBelowTheRunCancelsTheAcknowledgement() {
        var tracker = StoredPageAckTracker()
        [5, 9].forEach { tracker.recordStored(index: UInt64($0)) }
        tracker.recordFailure(index: 6)
        XCTAssertNil(tracker.ackIndex)
        XCTAssertEqual(tracker.storedCount, 0)
    }

    func testAFailureWithAnUnknownIndexCancelsTheAcknowledgement() {
        var tracker = StoredPageAckTracker()
        tracker.recordStored(index: 5)
        tracker.recordFailure(index: nil)
        XCTAssertNil(tracker.ackIndex)
    }

    func testAFailedPageAboveTheRunKeepsEarlierPages() {
        var tracker = StoredPageAckTracker()
        tracker.recordStored(index: 5)
        tracker.recordFailure(index: 6)
        XCTAssertEqual(tracker.ackIndex, 5)
        XCTAssertEqual(tracker.storedCount, 1)
    }

    // MARK: The final limit

    private func tracker(_ pages: [Int]) -> StoredPageAckTracker {
        var tracker = StoredPageAckTracker()
        pages.forEach { tracker.recordStored(index: UInt64($0)) }
        return tracker
    }

    private func coverage(_ range: ClosedRange<Int>?, stored: [Int], flagged: [Int] = []) -> PageCoverage {
        var coverage = PageCoverage()
        if let range { coverage.setRange(oldest: range.lowerBound, newest: range.upperBound) }
        stored.forEach { coverage.stored($0) }
        flagged.forEach { coverage.flagged($0) }
        return coverage
    }

    func testACompleteReadFreesUpToTheLastStoredPage() {
        let pages = Array(5...9)
        XCTAssertEqual(tracker(pages).freeing(within: coverage(5...9, stored: pages)), .free(through: 9, pages: 5))
        // A page written during the sync arrived too.
        XCTAssertEqual(tracker(Array(5...10)).freeing(within: coverage(5...9, stored: Array(5...10))), .free(through: 10, pages: 6))
    }

    func testALostPageLowersTheLimitAndTheNumberOfPages() {
        let pages = [5, 6, 8, 9]
        XCTAssertEqual(tracker(pages).ackIndex, 9, "the tracker alone would free page 7, which never arrived")
        XCTAssertEqual(tracker(pages).freeing(within: coverage(5...9, stored: pages)), .free(through: 6, pages: 2, firstMissing: 7))
    }

    func testAFlaggedPageInTheRunIsFreedAndCounted() {
        let pages = [5, 7]
        XCTAssertEqual(tracker(pages).freeing(within: coverage(5...7, stored: pages, flagged: [6])), .free(through: 7, pages: 3))
        // A flagged page at the end is not above the last stored page, so it stays, as before.
        XCTAssertEqual(tracker([5]).freeing(within: coverage(5...6, stored: [5], flagged: [6])), .free(through: 5, pages: 1))
    }

    func testPagesOlderThanTheRangeAreNotCounted() {
        let pages = [3, 4, 5, 6]
        XCTAssertEqual(tracker(pages).freeing(within: coverage(5...9, stored: pages)), .free(through: 6, pages: 2))
    }

    func testTheTrackerStillStopsAtAnEncryptedPage() {
        var encrypted = tracker([5, 6])
        encrypted.recordEncrypted(index: 7)
        encrypted.recordStored(index: 8)
        XCTAssertEqual(encrypted.freeing(within: coverage(5...8, stored: [5, 6, 7, 8])), .free(through: 6, pages: 2))
        var first = StoredPageAckTracker()
        first.recordEncrypted(index: 5)
        XCTAssertEqual(first.freeing(within: coverage(5...5, stored: [5])), .skip(reason: "a page is encrypted"))
    }

    func testASkipSaysWhatStoppedIt() {
        XCTAssertEqual(tracker([]).freeing(within: coverage(5...9, stored: [])), .skip(reason: "no eligible pages", firstMissing: 5))
        XCTAssertEqual(tracker([5]).freeing(within: coverage(nil, stored: [5])),
                       .skip(reason: "the Pendant did not say which pages it holds"))
        XCTAssertEqual(tracker([6, 7]).freeing(within: coverage(5...7, stored: [6, 7])),
                       .skip(reason: "the oldest page did not arrive", firstMissing: 5))
        var unreadable = tracker([5, 6])
        unreadable.recordFailure(index: nil, reason: "received data could not be read")
        XCTAssertEqual(unreadable.freeing(within: coverage(5...6, stored: [5, 6])), .skip(reason: "received data could not be read"))
    }

    func testStoredPagesOlderThanTheRangeFreeNothing() {
        XCTAssertEqual(tracker([3, 4]).freeing(within: coverage(5...9, stored: [3, 4])),
                       .skip(reason: "the stored pages are older than the pages on the Pendant", firstMissing: 5))
        // The oldest page is here, but encrypted: that is what stops it, and no page is missing.
        var encrypted = tracker([3, 4])
        encrypted.recordEncrypted(index: 5)
        XCTAssertEqual(encrypted.freeing(within: coverage(5...5, stored: [3, 4, 5])), .skip(reason: "a page is encrypted"))
    }

    func testAMissingOldestPageIsNamedAlsoWhenTheTrackerStopsFirst() {
        var encrypted = StoredPageAckTracker()
        encrypted.recordEncrypted(index: 6)
        XCTAssertEqual(encrypted.freeing(within: coverage(5...6, stored: [6])), .skip(reason: "a page is encrypted", firstMissing: 5))
    }

    func testAnIndexThatTheDeleteCommandCannotCarryStillFreesNothing() {
        // Before the coverage existed, such an index freed nothing. The lower limit of the coverage must not change that.
        var tracker = tracker([5, 6])
        tracker.recordStored(index: UInt64(UInt32.max) + 1)
        guard case .skip = tracker.freeing(within: coverage(5...6, stored: [5, 6])) else { return XCTFail() }
    }

    // MARK: Pages that were freed

    func testFreedPagesDoNotOpenABlock() {
        var tracker = tracker([5, 6, 7])
        tracker.recordEncrypted(index: 8)
        tracker.drop(through: 6)
        XCTAssertEqual(tracker.storedCount, 1)
        [9, 10].forEach { tracker.recordStored(index: $0) }
        var coverage = coverage(5...12, stored: Array(5...10))
        coverage.drop(through: 6)
        XCTAssertEqual(tracker.freeing(within: coverage), .free(through: 7, pages: 1))
        XCTAssertNotNil(tracker.objection(to: 8, within: coverage))
        tracker.drop(through: 7)
        coverage.drop(through: 7)
        XCTAssertEqual(tracker.freeing(within: coverage), .skip(reason: "a page is encrypted"))
    }

    func testAFreedPageThatComesAgainStopsTheFreeing() {
        for again in 5...7 {
            var tracker = tracker([5, 6, 7])
            tracker.drop(through: 7)
            XCTAssertEqual(tracker.storedCount, 0)
            tracker.recordStored(index: UInt64(again))
            XCTAssertNil(tracker.ackIndex)
            tracker.recordStored(index: 8)
            var coverage = coverage(5...9, stored: Array(5...8))
            coverage.drop(through: 7)
            guard case .skip = tracker.freeing(within: coverage) else { return XCTFail("\(again)") }
        }
    }

    func testTheRunGoesOnAfterFreedPages() {
        var tracker = tracker([5, 6, 7])
        tracker.drop(through: 7)
        tracker.recordStored(index: 8)
        var coverage = coverage(5...9, stored: Array(5...8))
        coverage.drop(through: 7)
        XCTAssertEqual(tracker.freeing(within: coverage), .free(through: 8, pages: 1))
    }
}
