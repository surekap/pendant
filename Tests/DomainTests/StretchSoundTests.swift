import Domain
import XCTest

/// Sound at 0-50 s on the clock, nothing for 23 s, sound at 73-123 s. The audio has no silence, so it is 100 s long.
final class StretchSoundTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func recording(_ anchors: [(audio: Double, wall: Double)]) -> LibraryRecording {
        var recording = LibraryRecording(title: "T", source: .pendant(deviceName: "P"), startedAt: start)
        recording.clockAnchors = anchors.map { ClockAnchor(audioOffset: $0.audio, wallTime: start.addingTimeInterval($0.wall)) }
        return recording
    }

    private var withGap: LibraryRecording {
        recording(stride(from: 0.0, to: 100, by: 2).map { ($0, $0 < 50 ? $0 : $0 + 23) })
    }

    private func stretch(_ from: Double, _ to: Double) -> DateInterval {
        DateInterval(start: start.addingTimeInterval(from), end: start.addingTimeInterval(to))
    }

    private func sound(_ from: Double, _ to: Double) -> StretchSound { withGap.sound(in: stretch(from, to), audioSeconds: 100) }

    private func check(_ found: StretchSound, _ from: Double, _ to: Double, line: UInt = #line) {
        guard case .range(let a, let b) = found else { return XCTFail("\(found)", line: line) }
        XCTAssertEqual(a, from, accuracy: 0.001, line: line)
        XCTAssertEqual(b, to, accuracy: 0.001, line: line)
    }

    func testAStretchInTheGapHasNoSound() {
        XCTAssertEqual(sound(52, 71), .noSound)
        XCTAssertEqual(sound(50, 73), .noSound, "the whole gap")
        XCTAssertEqual(sound(60, 60.5), .noSound, "short, but that is not the reason")
    }

    func testTheGapWithHalfASecondOfSoundIsTooShort() {
        XCTAssertEqual(sound(49.5, 71), .tooShort)
        XCTAssertEqual(sound(52, 73.5), .tooShort)
        XCTAssertEqual(sound(49.75, 73.25), .tooShort, "both sides together")
    }

    func testTheGapWithSoundOnBothSidesIsExactlyThatSound() {
        check(sound(45, 78), 45, 55)
        check(sound(49.4, 73.6), 49.4, 50.6)
    }

    func testAStretchInSound() {
        check(sound(10, 20), 10, 20)
        check(sound(80, 90), 57, 67)
        check(sound(-30, 500), 0, 100)
    }

    func testOneSecondOfSoundIsEnough() {
        check(sound(10, 11), 10, 11)
        check(sound(49.5, 73.5), 49.5, 50.5)
        XCTAssertEqual(sound(10, 10.9), .tooShort)
    }

    func testBeforeAndAfterTheRecording() {
        XCTAssertEqual(sound(-60, -10), .outside)
        XCTAssertEqual(sound(200, 260), .outside)
        XCTAssertEqual(sound(-10, 0.5), .tooShort, "it reaches into the sound")
        XCTAssertEqual(sound(122.5, 200), .tooShort)
    }

    func testARecordingWithoutAnchors() {
        let plain = LibraryRecording(title: "P", source: .systemAudio, startedAt: start, endedAt: start.addingTimeInterval(100))
        check(plain.sound(in: stretch(40, 63)), 40, 63)
        check(plain.sound(in: stretch(40, 63), audioSeconds: 50), 40, 50)
        XCTAssertEqual(plain.sound(in: stretch(40, 40.5)), .tooShort)
        XCTAssertEqual(plain.sound(in: stretch(110, 120)), .outside)
        XCTAssertEqual(LibraryRecording(title: "E", source: .systemAudio, startedAt: start).sound(in: stretch(0, 10)), .outside, "nothing is known")
    }

    /// Each page starts 0.8 s later than the sound before it says. That is too little for a gap, but it adds up. So
    /// the times at the end of the first part seem to be later in the audio than the start of the second part.
    func testAClockThatDoesNotFitTheAudioIsNotCalledSilence() {
        let drift = pages(10, audio: 0, wall: 0, wallStep: 2.8) + pages(10, audio: 20, wall: 60, wallStep: 2.8)
        XCTAssertEqual(recording(drift).sound(in: stretch(24, 63), audioSeconds: 40), .unclear)
        // The clock was set back by 30 seconds in the middle, so the recording seems to end before this.
        let back = pages(10, audio: 0, wall: 100, wallStep: 2) + pages(10, audio: 20, wall: 90, wallStep: 2)
        XCTAssertEqual(recording(back).sound(in: stretch(111, 117), audioSeconds: 40), .unclear)
    }

    private func pages(_ count: Int, audio: Double, wall: Double, wallStep: Double) -> [(audio: Double, wall: Double)] {
        (0..<count).map { n in
            let place = Double(n)
            return (audio: audio + place * 2, wall: wall + place * wallStep)
        }
    }

    func testTheReasonIsTrue() {
        XCTAssertNil(StretchSound.range(from: 0, to: 2).problem(for: .delete))
        XCTAssertEqual(StretchSound.noSound.problem(for: .delete), "There is no sound in that stretch, so there is nothing to delete.")
        XCTAssertEqual(StretchSound.noSound.problem(for: .cut), "There is no sound in that stretch, so there is nothing to cut out.")
        for action in [StretchSound.Action.cut, .delete] {
            XCTAssertEqual(StretchSound.tooShort.problem(for: action), "Select at least one second of sound.")
            XCTAssertEqual(StretchSound.outside.problem(for: action), "Select a stretch inside one recording")
            XCTAssertEqual(StretchSound.unclear.problem(for: action), "The clock times of this recording do not fit its audio there, so the stretch cannot be found for certain.")
        }
    }

    func testTheLengthOfTheSoundIsGivenWhenTheClockSaysMore() {
        XCTAssertEqual(StretchSound.range(from: 45, to: 55).soundSeconds(differingFrom: 33), 10)
        XCTAssertNil(StretchSound.range(from: 45, to: 55).soundSeconds(differingFrom: 10))
        XCTAssertNil(StretchSound.range(from: 45, to: 55).soundSeconds(differingFrom: 11), "a second is no difference")
        XCTAssertNil(StretchSound.noSound.soundSeconds(differingFrom: 20))
    }
}
