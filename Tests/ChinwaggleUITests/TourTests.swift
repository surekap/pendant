import ChinwaggleUI
import XCTest

final class TourTests: XCTestCase {
    func testEveryStepCanBeSkippedAndIsKeptForLater() {
        var tour = TourProgress(ids: ["a", "b", "c"])
        tour.skip()
        tour.next()
        XCTAssertEqual(tour.current, "c")
        XCTAssertFalse(tour.isFinished)
        tour.skip()
        XCTAssertTrue(tour.isFinished)
        XCTAssertEqual(tour.later, ["a", "c"])
        XCTAssertNil(tour.current)
    }

    func testBackTakesTheStepOutOfLater() {
        var tour = TourProgress(ids: ["a", "b"])
        tour.back()
        XCTAssertEqual(tour.current, "a")
        tour.skip()
        tour.back()
        XCTAssertEqual(tour.current, "a")
        XCTAssertEqual(tour.later, [])
        tour.next()
        tour.next()
        XCTAssertTrue(tour.isFinished)
        XCTAssertEqual(tour.later, [])
    }

    func testAFinishedOrEmptyTourDoesNothingMore() {
        var empty = TourProgress(ids: [])
        XCTAssertTrue(empty.isFinished)
        empty.next()
        empty.skip()
        empty.back()
        XCTAssertEqual(empty.later, [])
        var tour = TourProgress(ids: ["a"])
        tour.next()
        tour.skip()
        tour.back()
        XCTAssertTrue(tour.isFinished)
        XCTAssertEqual(tour.later, [])
    }

    func testTheTourOpensOneTimeAndOnlyWithoutData() throws {
        for (hasData, opens) in [(false, true), (true, false)] {
            let name = "tour-test-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
            defer { defaults.removePersistentDomain(forName: name) }
            XCTAssertTrue(TourStore.holdsQuestions(defaults: defaults), "before the app decided, a question waits")
            TourStore.openAtFirstStart(hasData: hasData, defaults: defaults)
            XCTAssertEqual(defaults.bool(forKey: TourStore.openKey), opens)
            XCTAssertEqual(TourStore.holdsQuestions(defaults: defaults), opens, "a question waits only while the tour is open")
            defaults.set(false, forKey: TourStore.openKey)
            XCTAssertFalse(TourStore.holdsQuestions(defaults: defaults))
            TourStore.openAtFirstStart(hasData: false, defaults: defaults)
            XCTAssertFalse(defaults.bool(forKey: TourStore.openKey), "it does not open a second time")
        }
    }

    func testTheTourCanOpenAtAStep() {
        XCTAssertEqual(TourProgress(ids: ["a", "b", "c"], startAt: "b").current, "b")
        XCTAssertEqual(TourProgress(ids: ["a", "b"], startAt: "no such step").current, "a")
        XCTAssertTrue(TourProgress(ids: [], startAt: "a").isFinished)
    }

    func testAPlainStepHasNoLineOfWag() {
        let step = TourStep(plain: "privacy", title: "Where your recordings are", lines: [.init("lock", "On your Mac.")])
        XCTAssertTrue(step.isPlain)
        XCTAssertNil(step.wagSays)
        XCTAssertEqual(step.mood, .hush)
    }
}
