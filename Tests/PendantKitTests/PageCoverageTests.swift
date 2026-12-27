import Foundation
import XCTest
@testable import PendantKit

final class PageCoverageTests: XCTestCase {
    /// The range is 5 to 9 unless a test says otherwise.
    private func coverage(_ stored: [Int], flagged: [Int] = [], range: ClosedRange<Int>? = 5...9) -> PageCoverage {
        var coverage = PageCoverage()
        if let range { coverage.setRange(oldest: range.lowerBound, newest: range.upperBound) }
        stored.forEach { coverage.stored($0) }
        flagged.forEach { coverage.flagged($0) }
        return coverage
    }

    private func check(_ coverage: PageCoverage, complete: Bool, missing: [Int], limit: Int?, line: UInt = #line) {
        XCTAssertEqual(coverage.isComplete, complete, line: line)
        XCTAssertEqual(Array(coverage.missing), missing, line: line)
        XCTAssertEqual(coverage.safeLimit(9), limit, line: line)
    }

    // MARK: The table

    func testEveryPageStored() { check(coverage([5, 6, 7, 8, 9]), complete: true, missing: [], limit: 9) }
    func testALostPageStopsTheLimitBeforeIt() { check(coverage([5, 7, 8, 9]), complete: false, missing: [6], limit: 5) }
    func testALostOldestPageFreesNothing() { check(coverage([6, 7, 8, 9]), complete: false, missing: [5], limit: nil) }
    func testAFlaggedPageCountsAsHeld() { check(coverage([5, 7, 8, 9], flagged: [6]), complete: true, missing: [], limit: 9) }
    func testALostNewestPage() { check(coverage([5, 6, 7, 8]), complete: false, missing: [9], limit: 8) }
    func testOldPagesFromAnEarlierReadDoNotCount() { check(coverage([3, 4, 5, 6, 7]), complete: false, missing: [8, 9], limit: 7) }
    func testNoKnownRangeFreesNothing() { check(coverage([5, 6, 7, 8, 9], range: nil), complete: false, missing: [], limit: nil) }

    func testNewPagesDuringTheSync() {
        let pages = coverage(Array(5...11))
        check(pages, complete: true, missing: [], limit: 9)
        XCTAssertEqual(pages.safeLimit(11), 11)
        XCTAssertEqual(pages.safeLimit(20), 11, "the run ends at 11")
    }

    // MARK: The rules around the table

    func testALimitBelowTheRangeOrInsideTheRun() {
        let pages = coverage(Array(3...9))
        XCTAssertNil(pages.safeLimit(4))
        XCTAssertNil(pages.safeLimit(-1))
        XCTAssertEqual(pages.safeLimit(5), 5)
        XCTAssertEqual(pages.safeLimit(7), 7)
    }

    func testPagesThatArriveBeforeTheRangeAreJudgedWhenItIsKnown() {
        var pages = coverage([7, 5, 6], range: nil)
        XCTAssertNil(pages.safeLimit(7))
        pages.setRange(oldest: 5, newest: 8)
        XCTAssertEqual(Array(pages.missing), [8])
        XCTAssertEqual(pages.safeLimit(9), 7)
        pages.stored(8)
        XCTAssertTrue(pages.isComplete)
    }

    func testTheRangeIsSetOnce() {
        var pages = coverage([7, 8, 9])
        pages.setRange(oldest: 7, newest: 9)
        XCTAssertFalse(pages.isComplete)
        XCTAssertNil(pages.safeLimit(9))
    }

    func testAnInvalidRangeIsNotKnown() {
        for (oldest, newest) in [(-1, 9), (9, 5), (5, Int(Int32.max) + 1), (Int.min, Int.max)] {
            var pages = coverage([5, 6, 7, 8, 9], range: nil)
            pages.setRange(oldest: oldest, newest: newest)
            check(pages, complete: false, missing: [], limit: nil)
        }
    }

    func testAnImpossibleIndexIsIgnored() {
        let pages = coverage([5, -1, Int.min, Int.max, Int(Int32.max) + 1], flagged: [-7, Int.max])
        check(pages, complete: false, missing: [6, 7, 8, 9], limit: 5)
    }

    func testTheHighestValidIndexWorks() {
        let top = Int(Int32.max)
        let pages = coverage([top - 1, top], range: (top - 1)...top)
        XCTAssertTrue(pages.isComplete)
        XCTAssertEqual(pages.safeLimit(top), top)
    }

    // MARK: The range in a status

    private func status(_ oldest: Int?, _ newest: Int?, used: Int) -> PendantDeviceStatus {
        PendantDeviceStatus(totalPages: 100_000, freePages: 100_000 - used, oldestFlashPage: oldest, newestFlashPage: newest)
    }

    func testTheRangeHasAsManyPagesAsAreInUse() {
        // Bluetooth names one page more than the last one it holds; USB names the last one.
        XCTAssertEqual(status(1_347_500, 1_347_714, used: 214).heldPages, 1_347_500...1_347_713)
        XCTAssertEqual(status(1_347_500, 1_347_713, used: 214).heldPages, 1_347_500...1_347_713)
        XCTAssertEqual(status(0, 1, used: 1).heldPages, 0...0)
    }

    func testAnyOtherNumbersGiveNoRange() {
        XCTAssertNil(status(5, 11, used: 5).heldPages)
        XCTAssertNil(status(5, 8, used: 5).heldPages)
        XCTAssertNil(status(5, 5, used: 0).heldPages)
        XCTAssertNil(status(5, 4, used: 0).heldPages)
        XCTAssertNil(status(nil, 9, used: 5).heldPages)
        XCTAssertNil(status(5, nil, used: 5).heldPages)
        XCTAssertNil(status(-1, 4, used: 5).heldPages)
        XCTAssertNil(status(Int.max, Int.max, used: 5).heldPages)
        XCTAssertNil(PendantDeviceStatus(oldestFlashPage: 5, newestFlashPage: 9).heldPages)
        XCTAssertNil(status(5, 10, used: 5).storedRange, "the strict range is not loosened")
    }

    func testAStatusWhoseOldestPageIsTooLowFreesNothing() {
        // The Pendant really holds 5 to 9. These numbers do not fit together, so no range is known.
        XCTAssertNil(status(1, 9, used: 5).heldPages)
        // These fit by accident. The page that does not exist is missing, so the run never starts.
        XCTAssertEqual(status(4, 9, used: 5).heldPages, 4...8)
        let pages = coverage([5, 6, 7, 8, 9], range: 4...8)
        XCTAssertEqual(Array(pages.missing), [4])
        XCTAssertNil(pages.safeLimit(9))
    }

    // MARK: Many random reads

    /// SplitMix64, so that every run tests the same sequences.
    private struct Seeded: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    func testTheFinalLimitNeverCoversAPageThatTheMacDoesNotHold() {
        var random = Seeded(state: 11)
        var freed = 0, skipped = 0, lowered = 0
        for round in 0..<20_000 {
            let oldest = Int.random(in: 0...50, using: &random)
            let count = Int.random(in: 1...12, using: &random)
            let range = oldest...(oldest + count - 1)
            // Some rounds are nearly clean, so that real limits are tested too, and not only skips.
            let trouble = [0, 4, 12, 40].randomElement(using: &random)!
            func happens() -> Bool { Int.random(in: 0..<100, using: &random) < trouble }

            var arrivals = Array(max(0, oldest - (happens() ? 2 : 0))...(range.upperBound + Int.random(in: 0...3, using: &random)))
            arrivals.removeAll { _ in happens() } // lost
            if happens(), arrivals.count > 1 {
                arrivals.swapAt(.random(in: arrivals.indices, using: &random), .random(in: arrivals.indices, using: &random))
            }
            if happens(), let again = arrivals.randomElement(using: &random) { arrivals.append(again) }

            var tracker = StoredPageAckTracker()
            var gate = PendantSyncGate()
            var held = Set<Int>(), keep = Set<Int>()
            let statusAt = Int.random(in: 0...arrivals.count, using: &random)
            var decodeFailed = false
            // The highest stored page before the first one that must stay, for arrivals in order.
            var ordered = true, newestSoFar = -1, allowed: Int?
            for step in 0...arrivals.count {
                if step == statusAt {
                    let newest = range.upperBound + Int.random(in: 0...1, using: &random)
                    let first = status(oldest, newest, used: count)
                    gate.noteStatus(usedPages: first.usedPages, range: first.heldPages)
                }
                guard step < arrivals.count else { break }
                let index = arrivals[step]
                if index <= newestSoFar { ordered = false }
                newestSoFar = max(newestSoFar, index)
                if happens(), happens() { tracker.recordFailure(index: nil); decodeFailed = true }
                if happens() {
                    gate.notePage(.failed, index: index, at: 0)
                    tracker.recordFailure(index: UInt64(index))
                    keep.insert(index)
                } else if happens() {
                    gate.notePage(.flagged, index: index, at: 0)
                    held.insert(index)
                } else if happens() {
                    gate.notePage(.stored, index: index, at: 0)
                    tracker.recordEncrypted(index: UInt64(index))
                    held.insert(index)
                    keep.insert(index)
                } else {
                    gate.notePage(.stored, index: index, at: 0)
                    tracker.recordStored(index: UInt64(index))
                    held.insert(index)
                    if keep.isEmpty { allowed = index }
                }
            }

            // The other direction: the limit is as high as the rules allow. For pages in order the expectation does
            // not use the tracker at all.
            let top = ordered ? (decodeFailed ? nil : allowed) : tracker.ackIndex.map { Int($0) }
            let expected = top.flatMap { top in top < oldest ? nil : (oldest...top).prefix(while: held.contains).last }
            let decision = tracker.freeing(within: gate.coverage)
            if case .free(let through, _, let firstMissing) = decision {
                XCTAssertEqual(Int(through), expected, "round \(round)")
                XCTAssertEqual(firstMissing, expected == top ? nil : expected.map { $0 + 1 }, "round \(round)")
            } else {
                XCTAssertNil(expected, "round \(round): frees less than the rules allow")
            }

            switch decision {
            case .skip(let reason, _):
                skipped += 1
                XCTAssertFalse(reason.isEmpty)
            case .free(let through, let pages, _):
                freed += 1
                let limit = Int(through)
                XCTAssertFalse(decodeFailed, "round \(round)")
                XCTAssertGreaterThanOrEqual(limit, oldest, "round \(round)")
                XCTAssertTrue((oldest...limit).allSatisfy(held.contains), "round \(round): frees a page that is not held")
                XCTAssertTrue(keep.allSatisfy { $0 > limit }, "round \(round): frees an encrypted or failed page")
                XCTAssertLessThanOrEqual(UInt64(limit), tracker.ackIndex ?? 0, "round \(round): frees more than before")
                XCTAssertEqual(pages, limit - oldest + 1, "round \(round)")
                if UInt64(limit) < tracker.ackIndex! { lowered += 1 }
            }
        }
        // The test means nothing if one of these never happens.
        XCTAssertGreaterThan(freed, 1_000)
        XCTAssertGreaterThan(skipped, 1_000)
        XCTAssertGreaterThan(lowered, 100)
    }

    // MARK: Pages that were freed

    private func stored(_ pages: [Int]) -> PageCoverage {
        var coverage = PageCoverage()
        coverage.setRange(oldest: 5, newest: 9)
        pages.forEach { coverage.stored($0) }
        return coverage
    }

    func testFreedPagesAreForgotten() {
        var all = stored([5, 6, 7, 8, 9])
        all.drop(through: 6)
        XCTAssertEqual(all.range, 7...9)
        XCTAssertTrue(all.isComplete)
        XCTAssertEqual(all.safeLimit(9), 9)
        var gap = stored([5, 6, 7, 9])
        gap.drop(through: 6)
        XCTAssertEqual(Array(gap.missing), [8])
        XCTAssertEqual(gap.safeLimit(9), 7)
    }

    func testAFreedRangeNeverTakesTheEnd() {
        for index in [-1, 4, 9, 10, Int.max] {
            var coverage = stored([5, 6, 7, 8, 9])
            coverage.drop(through: index)
            XCTAssertEqual(coverage.range, 5...9, "\(index)")
            XCTAssertEqual(coverage.safeLimit(9), 9)
        }
        var unknown = PageCoverage()
        unknown.stored(5)
        unknown.drop(through: 5)
        XCTAssertNil(unknown.range)
    }
}
