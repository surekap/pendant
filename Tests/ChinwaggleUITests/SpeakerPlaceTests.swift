import XCTest
@testable import ChinwaggleUI

final class SpeakerPlaceTests: XCTestCase {
    func testALabelWithANumberGivesThatPlace() {
        XCTAssertEqual(SpeakerPlace.of(label: "Speaker 1"), 0)
        XCTAssertEqual(SpeakerPlace.of(label: "Speaker 12"), 11)
        XCTAssertEqual(SpeakerPlace.of(label: "SPEAKER_03"), 2)
    }

    func testOtherLabelsGiveTheSamePlaceEachTime() {
        XCTAssertEqual(SpeakerPlace.of(label: "Meera"), SpeakerPlace.of(label: "Meera"))
        XCTAssertGreaterThanOrEqual(SpeakerPlace.of(label: ""), 0)
        XCTAssertGreaterThanOrEqual(SpeakerPlace.of(label: "Speaker 0"), 0)
        XCTAssertGreaterThanOrEqual(SpeakerPlace.of(label: String(repeating: "å", count: 5_000)), 0)
    }
}
