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
}
