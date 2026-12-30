import ChinwaggleUI
import XCTest

final class SayingTests: XCTestCase {
    private let all = [Saying.emptyList(fact: "New recordings come here."), .macWrites, .noSpeech, .longTalk("1 h 12 min")]

    func testWithoutWagOnlyTheFactIsShown() {
        for saying in all {
            XCTAssertEqual(saying.title(showsWag: false), saying.fact)
            XCTAssertNil(saying.detail(showsWag: false))
        }
    }

    func testWithWagTheFactIsStillShown() {
        for saying in all {
            let shown = [saying.title(showsWag: true), saying.detail(showsWag: true) ?? ""]
            XCTAssertTrue(shown.contains(saying.fact), saying.fact)
        }
    }

    func testAPlainSayingIsTheSameWithAndWithoutWag() {
        let plain = Saying(fact: "The Mac cannot be reached.")
        XCTAssertEqual(plain.title(showsWag: true), plain.fact)
        XCTAssertNil(plain.detail(showsWag: true))
    }
}
