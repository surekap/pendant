import ChinwaggleUI
import XCTest

final class MotionTests: XCTestCase {
    func testReduceMotionMakesEachChangeAShortFade() {
        for kind in [LookMotion.Kind.small, .normal, .large] { XCTAssertEqual(LookMotion.duration(kind, reduce: true), 0.2) }
        XCTAssertFalse(LookMotion.repeats(reduce: true))
    }

    func testTheDurationsOfTheDesign() {
        XCTAssertEqual(LookMotion.duration(.small, reduce: false), 0.16)
        XCTAssertEqual(LookMotion.duration(.normal, reduce: false), 0.3)
        XCTAssertEqual(LookMotion.duration(.large, reduce: false), 0.45)
        XCTAssertTrue(LookMotion.repeats(reduce: false))
    }
}
