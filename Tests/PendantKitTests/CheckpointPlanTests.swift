import XCTest
@testable import PendantKit

/// When pages are freed during a read, and how far.
final class CheckpointPlanTests: XCTestCase {
    private func coverage(_ held: ClosedRange<Int>, range: ClosedRange<Int>? = 100...999) -> PageCoverage {
        var coverage = PageCoverage()
        if let range { coverage.setRange(oldest: range.lowerBound, newest: range.upperBound) }
        held.forEach { coverage.stored($0) }
        return coverage
    }

    func testACheckpointIsDueAfterFifteenSeconds() {
        var plan = CheckpointPlan()
        let coverage = coverage(100...160)
        XCTAssertNil(plan.next(at: 14, coverage: coverage) { _ in true })
        XCTAssertEqual(plan.next(at: 15, coverage: coverage) { _ in true }, 160)
        XCTAssertNil(plan.next(at: 15.1, coverage: coverage) { _ in true })
        XCTAssertNil(plan.next(at: 29.9, coverage: coverage) { _ in true })
        XCTAssertEqual(plan.next(at: 30, coverage: coverage) { _ in true }, 160)
    }

    func testFewPagesAreNotWorthACommand() {
        var plan = CheckpointPlan()
        XCTAssertNil(plan.next(at: 15, coverage: coverage(100...118)) { _ in true })
        XCTAssertEqual(plan.next(at: 15.3, coverage: coverage(100...119)) { _ in true }, 119, "a no does not start the pause again")
    }

    func testItStopsBeforeTheFirstPageThatIsNotConfirmed() {
        var plan = CheckpointPlan()
        XCTAssertNil(plan.next(at: 15, coverage: coverage(100...160)) { $0 != 100 })
        XCTAssertEqual(plan.next(at: 15, coverage: coverage(100...160)) { $0 != 130 }, 129)
        var gap = coverage(100...129)
        (131...160).forEach { gap.stored($0) }
        XCTAssertEqual(plan.next(at: 30, coverage: gap) { _ in true }, 129)
        XCTAssertNil(plan.next(at: 45, coverage: coverage(101...160)) { _ in true })
    }

    func testTheEndOfTheRangeStays() {
        var plan = CheckpointPlan()
        XCTAssertEqual(plan.next(at: 15, coverage: coverage(100...999)) { _ in true }, 998)
        XCTAssertEqual(plan.next(at: 30, coverage: coverage(100...1_100)) { _ in true }, 998, "also with pages that were recorded meanwhile")
        XCTAssertNil(plan.next(at: 45, coverage: coverage(5...5, range: 5...5)) { _ in true })
    }

    func testWithoutAKnownRangeNothingIsDue() {
        var plan = CheckpointPlan()
        XCTAssertNil(plan.next(at: 15, coverage: coverage(100...160, range: nil)) { _ in true })
    }
}
