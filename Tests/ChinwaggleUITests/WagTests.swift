import ChinwaggleUI
import XCTest

final class WagTests: XCTestCase {
    func testTheBarsOfEachMoodStayInTheFace() {
        for mood in WagMood.allCases {
            for high in mood.bars() { XCTAssertTrue((0...1).contains(high), "\(mood)") }
        }
    }

    func testAWrongSoundLevelStaysInTheFace() {
        for level in [7, -1, Double.nan, .infinity, -.infinity] {
            let bars = WagMood.live.bars(level: level)
            XCTAssertEqual(bars.count, 5)
            for high in bars { XCTAssertTrue((0...1).contains(high), "level \(level)") }
        }
    }

    func testTheMouthFollowsTheSound() {
        XCTAssertGreaterThan(WagMood.live.bars(level: 0.8)[2], WagMood.live.bars(level: 0.1)[2])
        XCTAssertGreaterThan(WagMood.live.bars(level: 0)[2], 0, "a silent mouth is still there")
    }

    func testTheQuietMoodsHaveNoBars() {
        XCTAssertTrue(WagMood.hush.bars().isEmpty)
        XCTAssertTrue(WagMood.done.bars().isEmpty)
    }

    func testWagDoesNotWagWhenThereIsAProblem() {
        XCTAssertFalse(WagMood.macNotReached.wags)
        XCTAssertFalse(WagMood.noDevice.wags)
        XCTAssertFalse(WagMood.hush.wags)
    }
}
