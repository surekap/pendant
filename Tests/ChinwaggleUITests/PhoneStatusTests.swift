import XCTest
@testable import ChinwaggleUI

final class PhoneStatusTests: XCTestCase {
    private func pick(problems: Int = 0, hasLink: Bool = true, macReached: Bool = true, pendantReady: Bool = false, macCollects: Bool = false) -> PhoneStatus {
        .pick(problems: problems, hasLink: hasLink, macReached: macReached, pendantReady: pendantReady, macCollects: macCollects)
    }

    func testAProblemComesFirstAndIsMarked() {
        XCTAssertEqual(pick(problems: 1, pendantReady: true), PhoneStatus(mood: .macNotReached, text: "1 problem", isProblem: true))
        XCTAssertEqual(pick(problems: 3, hasLink: false).text, "3 problems")
    }

    func testTheOrderOfTheOtherFacts() {
        XCTAssertEqual(pick(hasLink: false, pendantReady: true).text, "Not linked with the Mac")
        XCTAssertEqual(pick(macReached: false, pendantReady: true).text, "Mac not reached")
        XCTAssertEqual(pick(pendantReady: true, macCollects: true).text, "The Mac collects")
        XCTAssertEqual(pick(pendantReady: true), PhoneStatus(mood: .hello, text: "Pendant connected", isProblem: false))
        XCTAssertEqual(pick(), PhoneStatus(mood: .noDevice, text: "No Pendant connected", isProblem: false))
    }

    func testOnlyAProblemIsMarked() {
        for hasLink in [true, false] { for reached in [true, false] { XCTAssertFalse(pick(hasLink: hasLink, macReached: reached).isProblem) } }
    }
}
