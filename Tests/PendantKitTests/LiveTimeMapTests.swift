import XCTest
@testable import PendantKit

final class LiveTimeMapTests: XCTestCase {
    func testSoundWithoutAHoleKeepsItsTime() {
        var map = LiveTimeMap()
        map.add(samples: 16_000, at: 0)
        map.add(samples: 16_000, at: 1.0004)
        XCTAssertEqual(map.range(0.5, 1.5).lowerBound, 0.5, accuracy: 0.001)
        XCTAssertEqual(map.range(0.5, 1.5).upperBound, 1.5, accuracy: 0.001)
    }

    /// Two seconds of sound, then the clock goes on 8 seconds later. The engine does not see that.
    func testAfterAJumpTheTimeIsRight() {
        var map = LiveTimeMap()
        map.add(samples: 32_000, at: 0)
        map.add(samples: 32_000, at: 10)
        XCTAssertEqual(map.range(2.5, 3), 10.5...11)
        XCTAssertEqual(map.range(1.5, 2), 1.5...2, "up to the jump")
        XCTAssertEqual(map.range(1, 2.4), 10...10.4, "Apple gives the pause to the word after it")
    }

    /// A range cannot be made from such a time: the app would end.
    func testATimeThatIsNoNumberDoesNoHarm() {
        var map = LiveTimeMap()
        XCTAssertEqual(map.range(.nan, .nan), 0...0)
        map.add(samples: 32_000, at: 3)
        XCTAssertEqual(map.range(.nan, .nan), 5...5)
        XCTAssertEqual(map.range(1, .infinity), 4...5)
    }

    func testTheFirstSoundCanBeLater() {
        var map = LiveTimeMap()
        XCTAssertEqual(map.range(0, 1), 0...1, "nothing yet")
        map.add(samples: 16_000, at: 3)
        XCTAssertEqual(map.range(0, 1), 3...4)
    }
}
