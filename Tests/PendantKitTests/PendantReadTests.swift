import Foundation
import XCTest
import Domain
@testable import PendantKit

/// The state of one read: which pages arrived, and which of them may be freed.
final class PendantReadTests: XCTestCase {
    private func ingestion(_ index: Int, encrypted: Bool = false) -> PendantPageIngestion {
        let id = PendantPageIdentity(deviceID: "dev", sessionID: "1", runID: "1", sequence: index, pageIndex: index)
        let record = PendantPageRecord(identity: id, rawPageHash: "\(index)", receivedAt: Date(timeIntervalSince1970: 0), state: .received, verification: .pending)
        let audio = FlashPageAudio(pcmOmni: nil, pcmDirectional: nil, pcmBeamforming: nil, codecBeamforming: nil, codecManualBeamforming: nil,
                                   pcmManualBeamforming: nil, didStartRecording: nil, didStopRecording: nil, codecType: nil, numFrames: nil,
                                   degreeArrival: nil, hasEncryptedCodecPayload: true)
        let summary = FlashPageSummary(timestamp: 1, bootUptime: nil, chunks: encrypted ? [FlashPageChunk(timeOffset: nil, audioData: audio)] : [])
        let buffer = PendantStorageBuffer(ingestType: nil, session: 1, run: 1, sequence: UInt64(index), pageIndex: UInt64(index), flashPage: Data([1]), pageError: nil)
        return PendantPageIngestion(result: .stored(record), storageBuffer: buffer, summary: summary, arrivedHash: "\(index)")
    }

    private func read(_ range: ClosedRange<Int>? = 100...199) -> PendantRead {
        var read = PendantRead()
        if let range { read.noteStatus(usedPages: range.count, range: range, at: 0) }
        return read
    }

    private func store(_ pages: some Sequence<Int>, in read: inout PendantRead, encrypted: Set<Int> = []) {
        for n in pages { read.stored(ingestion(n, encrypted: encrypted.contains(n)), at: 1) }
    }

    private func through(_ read: PendantRead) -> Int? {
        guard case .free(let index, _, _) = read.tracker.freeing(within: read.coverage) else { return nil }
        return Int(index)
    }

    private let diskError = POSIXError(.EIO)

    func testPagesOfAnOldReadBeforeTheOldestPageDoNotCount() {
        var read = read()
        store([150, 151, 152], in: &read)
        XCTAssertNil(through(read))
        store(100...140, in: &read)
        XCTAssertEqual(through(read), 140, "150 did not arrive again yet")
        XCTAssertNil(read.pages.pages[150])
        store(141...199, in: &read)
        XCTAssertEqual(through(read), 199)
        XCTAssertEqual(read.finish(pagesReceived: 103, elapsed: 2, isIdle: false, unhandled: 0), .caughtUp)
    }

    func testAPageThatCameOnlyBeforeTheOldestPageIsMissing() {
        var read = read()
        store([150, 151, 152], in: &read)
        store((100...199).filter { $0 != 151 }, in: &read)
        XCTAssertEqual(through(read), 150)
        XCTAssertEqual(Array(read.coverage.missing), [151])
        XCTAssertNil(read.finish(pagesReceived: 102, elapsed: 2, isIdle: false, unhandled: 0))
    }

    func testAnEncryptedPageIsJudgedAgain() {
        var read = read()
        store([150, 151, 152], in: &read, encrypted: [151])
        store(100...199, in: &read, encrypted: [151])
        XCTAssertEqual(through(read), 150)
    }

    func testAPageThatCouldNotBeStoredTheFirstTimeIsGoodTheSecondTime() {
        var read = read()
        store([150], in: &read)
        read.failed(PageStoreFailure(diskError, index: 151), at: 1)
        store([152], in: &read)
        store(100...199, in: &read)
        XCTAssertEqual(through(read), 199)
    }

    func testAClashBeforeTheOldestPageStopsTheWholeRead() {
        let id = PendantPageIdentity(deviceID: "dev", sessionID: "1", runID: "1", sequence: 151, pageIndex: 151)
        var read = read()
        read.failed(PageStoreFailure(PendantPageLedgerError.payloadCollision(identity: id, existingHash: "a", incomingHash: "b"), index: 151), at: 1)
        store(100...199, in: &read)
        XCTAssertNil(through(read), "a number that was used twice makes the others doubtful")
    }

    func testTheOldestPageASecondTimeStopsFreeing() {
        for encryptedFirst in [false, true] {
            var read = read()
            store(100...120, in: &read, encrypted: encryptedFirst ? [100] : [])
            store(100...199, in: &read)
            XCTAssertNil(through(read))
        }
        // Also when the pendant could not read it one of the times.
        var flagged = read()
        let first = flagged.flaggedArrives(100, at: 1)
        flagged.flagged(100, copy: ingestion(100).record, arrival: first, at: 1)
        store(100...199, in: &flagged)
        XCTAssertNil(through(flagged))
        var later = read()
        store(100...120, in: &later)
        _ = later.flaggedArrives(100, at: 1)
        XCTAssertNil(through(later))
    }

    func testAPageOutOfOrderAfterTheOldestStopsFreeing() {
        var read = read()
        store([150, 100, 101, 151, 102], in: &read)
        store(103...199, in: &read)
        XCTAssertNil(through(read))
    }

    func testWithoutARangeTheFirstPagesFollowTheOldRules() {
        var late = read(nil)
        store([150, 151, 100, 101], in: &late)
        late.noteStatus(usedPages: 100, range: 100...199, at: 1)
        store(102...199, in: &late)
        XCTAssertNil(through(late), "the oldest page came before the range was known, and out of order")

        var again = read(nil)
        store([100], in: &again, encrypted: [100])
        again.noteStatus(usedPages: 100, range: 100...199, at: 1)
        store(100...199, in: &again)
        XCTAssertNil(through(again), "the oldest page comes a second time")

        var normal = read(nil)
        store([100, 101], in: &normal)
        normal.noteStatus(usedPages: 100, range: 100...199, at: 1)
        store(102...199, in: &normal)
        XCTAssertEqual(through(normal), 199)

        var known = read(nil)
        store([150, 151], in: &known)
        known.noteStatus(usedPages: 100, range: 100...199, at: 1)
        store(100...199, in: &known)
        XCTAssertEqual(through(known), 199)

        var never = read(nil)
        store([150, 100, 101], in: &never)
        XCTAssertNil(through(never))
    }

    func testDataThatCouldNotBeReadStopsFreeingAlsoBeforeTheOldestPage() {
        var before = read()
        store([150], in: &before)
        before.unreadableData()
        store(100...199, in: &before)
        XCTAssertNil(through(before))
        var after = read()
        store(100...150, in: &after)
        after.unreadableData()
        store(151...199, in: &after)
        XCTAssertNil(through(after))
        var noIndex = read()
        noIndex.failed(PageStoreFailure(diskError, index: nil), at: 1)
        store(100...199, in: &noIndex)
        XCTAssertNil(through(noIndex))
        var early = PendantRead()
        early.unreadableData()
        early.begin(countsForFreeing: true)
        early.noteStatus(usedPages: 100, range: 100...199, at: 0)
        store(100...199, in: &early)
        XCTAssertNil(through(early), "it came just before the read")
    }

    func testAFlaggedPageKeepsItsPlaceWhileItsCopyIsLookedFor() {
        // The look at the copy takes time. Page 101 is handled before it ends, and must not be forgotten.
        var read = read()
        let arrival = read.flaggedArrives(100, at: 1)
        store([101], in: &read)
        read.flagged(100, copy: ingestion(100).record, arrival: arrival, at: 1)
        store(102...199, in: &read)
        XCTAssertEqual(through(read), 199)
        XCTAssertNotNil(read.pages.pages[100])
    }

    func testACopyOfAnOldReadDoesNotCountAfterTheOldestPage() {
        var read = read()
        let arrival = read.flaggedArrives(150, at: 1)
        store([100], in: &read)
        read.flagged(150, copy: ingestion(150).record, arrival: arrival, at: 1)
        XCTAssertNil(read.pages.pages[150])
        store((101...199).filter { $0 != 150 }, in: &read)
        XCTAssertEqual(through(read), 149)
    }

    func testAReadThatDoesNotCountForFreeingFreesNothing() {
        var read = PendantRead()
        read.begin(countsForFreeing: false)
        read.noteStatus(usedPages: 100, range: 100...199, at: 0)
        store(100...199, in: &read)
        XCTAssertNil(through(read))
        XCTAssertEqual(read.finish(pagesReceived: 100, elapsed: 2, isIdle: false, unhandled: 0), .caughtUp)
    }

    func testNothingIsFreedAfterFreeingWasForbidden() {
        var read = read()
        store([150], in: &read)
        read.forbidFreeing("a new connection began")
        store(100...199, in: &read)
        XCTAssertNil(through(read))
    }

    func testVerifiedLivePagesTakeThePlaceOfARead() {
        let records = (5...7).map { ingestion($0).record }
        var read = PendantRead()
        let plan = LivePagePlan(verified: 5...7, outstanding: nil)
        read.use(plan, records: records)
        XCTAssertEqual(read.tracker.freeing(within: plan.coverage(of: records)), .free(through: 7, pages: 3))
        XCTAssertEqual(read.pages.pages.count, 3)
        var unreadable = PendantRead()
        unreadable.unreadableData()
        unreadable.use(plan, records: records)
        guard case .skip = unreadable.tracker.freeing(within: plan.coverage(of: records)) else { return XCTFail() }
    }

    func testPagesOfAnOldReadAtTheEndOfTheRangeDoNotEndTheRead() {
        var read = read()
        store(190...199, in: &read)
        store([100], in: &read)
        XCTAssertNil(read.finish(pagesReceived: 11, elapsed: 60, isIdle: false, unhandled: 0), "the backlog only begins")
    }

    // MARK: Pages that were freed

    func testTheFirstPageAfterFreedOnesDoesNotStartTheStateAgain() {
        // Page 121 becomes the oldest one before it arrives. What stopped the freeing must still stop it.
        var read = read()
        store(100...120, in: &read)
        read.drop(through: 120)
        XCTAssertEqual(read.coverage.range, 121...199)
        XCTAssertNil(read.pages.pages[120])
        read.unreadableData()
        store(121...199, in: &read)
        XCTAssertNil(through(read))

        var early = self.read(nil)
        store(100...120, in: &early)
        early.noteStatus(usedPages: 100, range: 100...199, at: 1)
        early.drop(through: 120)
        store([130], in: &early)
        store(121...199, in: &early)
        XCTAssertNil(through(early), "out of order")
    }

    func testAnyFreedPageThatComesAgainStopsTheFreeing() {
        for kind in 0..<4 {
            var read = read()
            store(100...150, in: &read)
            read.drop(through: 120)
            XCTAssertEqual(through(read), 150)
            switch kind {
            case 0: store([110], in: &read)
            case 1: store([110], in: &read, encrypted: [110])
            case 2: read.failed(PageStoreFailure(diskError, index: 110), at: 1)
            default: _ = read.flaggedArrives(110, at: 1)
            }
            store(151...199, in: &read)
            XCTAssertNil(through(read), "\(kind)")
        }
    }

    func testTheEndOfTheRangeIsNeverDropped() {
        var read = read()
        store(100...199, in: &read)
        read.drop(through: 199)
        XCTAssertEqual(read.coverage.range, 100...199)
        XCTAssertEqual(read.pages.pages.count, 100, "all parts of the state stay together")
        XCTAssertEqual(through(read), 199)
    }
}

private extension PendantPageIngestion {
    var record: PendantPageRecord { switch result { case .stored(let record), .duplicate(let record): record } }
}
