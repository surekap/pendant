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

    // MARK: - Clocks that do not run like the audio

    private struct Shape {
        let name: String
        let recording: LibraryRecording
        let seconds: Double
    }

    private func pages(_ count: Int, audio: Double, wall: Double, wallStep: Double = 2) -> [(audio: Double, wall: Double)] {
        (0..<count).map { n in
            let place = Double(n)
            return (audio: audio + place * 2, wall: wall + place * wallStep)
        }
    }

    private var steady: Shape { Shape(name: "steady", recording: recording(pages(50, audio: 0, wall: 0)), seconds: 100) }
    private var gap: Shape { Shape(name: "gap", recording: withGap, seconds: 100) }
    /// The clock is 0.8 s ahead more with each page: too little for a gap, but it adds up.
    private var drift: Shape {
        Shape(name: "drift", recording: recording(pages(10, audio: 0, wall: 0, wallStep: 2.8) + pages(10, audio: 20, wall: 60, wallStep: 2.8)), seconds: 40)
    }
    /// The page at 20 s starts 1.3 s before the one before it ends.
    private var step: Shape { Shape(name: "step", recording: recording(pages(10, audio: 0, wall: 0) + pages(10, audio: 20, wall: 18.7)), seconds: 40) }
    private func setBack(_ seconds: Double) -> Shape {
        Shape(name: "set back \(seconds)", recording: recording(pages(20, audio: 0, wall: 4_000) + pages(20, audio: 40, wall: 4_040 - seconds)), seconds: 80)
    }
    /// The clock is set back by 30 s, and the 10 s after that end before the latest time of the first part.
    private var shortAfterSetBack: Shape {
        Shape(name: "short part after set back", recording: recording(pages(20, audio: 0, wall: 4_000) + pages(5, audio: 40, wall: 4_010)), seconds: 50)
    }
    /// The first 4 s of sound are on pages without a time.
    private var lateAnchor: Shape { Shape(name: "late anchor", recording: recording(pages(48, audio: 4, wall: 104)), seconds: 100) }
    private var alwaysBehind: Shape { Shape(name: "a little behind on each page", recording: recording(pages(30, audio: 0, wall: 0, wallStep: 1.98)), seconds: 60) }
    private var oneAnchor: Shape { Shape(name: "one anchor", recording: recording([(audio: 0, wall: 5)]), seconds: 60) }
    /// Each page has two anchors, and the second one is 0.5 s later.
    private var duplicates: Shape {
        let anchors = pages(30, audio: 0, wall: 0).flatMap { [$0, (audio: $0.audio, wall: $0.wall + 0.5)] }
        return Shape(name: "duplicate anchors", recording: recording(anchors), seconds: 60)
    }
    private var shapes: [Shape] {
        [steady, gap, drift, step, setBack(30), setBack(3_600), shortAfterSetBack, lateAnchor, alwaysBehind, oneAnchor, duplicates]
    }

    private func selections(of shape: Shape) -> [DateInterval] {
        let starts = shape.recording.clockAnchors.map { $0.wallTime.timeIntervalSince(start) }
        var all = Set<Double>()
        for anchor in starts { for shift in [-3, -0.7, -0.01, 0, 0.4, 1.1, 1.9] { all.insert(anchor + shift) } }
        return all.flatMap { from in [1, 1.3, 2.6, 7.5, 24, 61, 4_000].map { stretch(from, from + $0) } }
    }

    func testEveryMomentOfARangeIsInTheSelection() {
        for shape in shapes {
            var accepted = 0
            for selection in selections(of: shape) {
                guard case .range(let from, let to) = shape.recording.sound(in: selection, audioSeconds: shape.seconds) else { continue }
                accepted += 1
                XCTAssertLessThanOrEqual(to, shape.seconds)
                // The clock is a straight line inside each page, so the ends of each page are enough.
                let edges = shape.recording.clockAnchors.map(\.audioOffset).filter { $0 > from && $0 < to }
                let moments = [from, to - 0.0001] + edges + edges.map { $0 - 0.0001 }
                let outside = moments.filter { moment in
                    let time = shape.recording.wallClock(atOffset: moment)
                    return time.timeIntervalSince(selection.start) < -0.05 || time.timeIntervalSince(selection.end) > 0.05
                }
                if !outside.isEmpty { return XCTFail("\(shape.name): \(selection) gives \(from)-\(to), outside at \(outside)") }
            }
            XCTAssertGreaterThan(accepted, shape.recording.clockAnchors.count, shape.name)
        }
    }

    /// A range leaves out at most 2 seconds of the selected sound, and the reason is true when there is none.
    func testNoSelectedSoundIsLeftOutInSilence() {
        for shape in shapes {
            let moments = stride(from: 0.125, to: shape.seconds, by: 0.25).map { ($0, shape.recording.wallClock(atOffset: $0)) }
            // One sample wider, because the second place can be shorter than the time between two samples.
            func twoPlaces(_ selection: DateInterval) -> Bool {
                let near = moments.filter { $0.1.timeIntervalSince(selection.start) > -0.25 && $0.1.timeIntervalSince(selection.end) < 0.25 }.map(\.0)
                return zip(near, near.dropFirst()).contains { $1 - $0 > 0.3 }
            }
            for selection in selections(of: shape) {
                let selected = moments.filter { selection.start <= $0.1 && $0.1 <= selection.end }.map(\.0)
                let sound = shape.recording.sound(in: selection, audioSeconds: shape.seconds)
                let fits: Bool = switch sound {
                case .range(let from, let to): Double(selected.count { $0 < from || $0 > to }) * 0.25 <= 2.25
                case .noSound, .outside: selected.count <= 1
                case .tooShort: Double(selected.count) * 0.25 <= 1.25
                case .unclear: twoPlaces(selection)
                }
                if !fits { return XCTFail("\(shape.name): \(selection) gives \(sound), selected \(selected.count) moments") }
            }
        }
    }

    func testSteadyRecordingsAndRealGapsGiveTheSameRangesAsBefore() {
        func before(_ time: Double, gap: Bool) -> Double {
            guard gap else { return min(max(time, 0), 100) }
            return time < 50 ? max(time, 0) : time < 73 ? 50 : min(time - 23, 100)
        }
        for (shape, hasGap) in [(steady, false), (gap, true)] {
            for selection in selections(of: shape) {
                let from = before(selection.start.timeIntervalSince(start), gap: hasGap), to = before(selection.end.timeIntervalSince(start), gap: hasGap)
                let sound = shape.recording.sound(in: selection, audioSeconds: 100)
                if to - from > 1.01 { check(sound, from, to) } else if to - from < 0.99, case .range = sound { XCTFail("\(selection)") }
            }
        }
    }

    func testADriftingClockIsFollowedPageByPage() {
        // Page 7 is at 19.6-21.6 on the clock, and at 14-16 in the audio.
        check(drift.recording.sound(in: stretch(20, 24), audioSeconds: 40), 14.4, 17.6)
        check(drift.recording.sound(in: stretch(24, 63), audioSeconds: 40), 17.6, 22.2)
    }

    func testAnOverlapOfPagesGivesTheNarrowerRange() {
        // 19 s on the clock is at 19 s and at 20.3 s in the audio.
        check(step.recording.sound(in: stretch(19, 30), audioSeconds: 40), 20.3, 31.3)
        check(step.recording.sound(in: stretch(10, 19.5), audioSeconds: 40), 10, 19.5)
        check(step.recording.sound(in: stretch(10, 30), audioSeconds: 40), 10, 31.3)
    }

    func testAClockThatWasSetBackIsOnlyClearWhereEachTimeIsUnique() {
        let back = setBack(30).recording // 4000-4040, then 4010-4050
        XCTAssertEqual(back.sound(in: stretch(4_015, 4_030), audioSeconds: 80), .unclear)
        XCTAssertEqual(back.sound(in: stretch(4_015, 4_016.5), audioSeconds: 80), .unclear, "two short places, 30 s from each other")
        check(back.sound(in: stretch(4_002, 4_008), audioSeconds: 80), 2, 8)
        check(back.sound(in: stretch(4_042, 4_049), audioSeconds: 80), 72, 79)
        XCTAssertEqual(back.sound(in: stretch(3_000, 5_000), audioSeconds: 80), .range(from: 0, to: 80))
        let hour = setBack(3_600).recording // 4000-4040, then 440-480
        check(hour.sound(in: stretch(445, 460), audioSeconds: 80), 45, 60)
        XCTAssertEqual(hour.sound(in: stretch(1_000, 1_100), audioSeconds: 80), .noSound)
    }

    func testSoundBeforeTheFirstAnchorHasTheTimeThatItShows() {
        check(lateAnchor.recording.sound(in: stretch(101, 110), audioSeconds: 100), 1, 10)
    }

    func testAnOffsetFoundForATimeShowsThatTime() {
        for shape in shapes {
            for offset in stride(from: 0.1, to: shape.seconds, by: 0.7) {
                let time = shape.recording.wallClock(atOffset: offset)
                for edge in [RangeEdge.start, .end] {
                    guard let found = shape.recording.audioOffset(atWallClock: time, edge: edge, audioSeconds: shape.seconds) else { return XCTFail(shape.name) }
                    let shown = shape.recording.wallClock(atOffset: found).timeIntervalSince(time)
                    if abs(shown) > 0.05 { return XCTFail("\(shape.name): \(offset) comes back as \(found), off by \(shown) s") }
                }
            }
        }
    }

    func testTheSpanAndTheBurstsHoldAllOfTheSound() {
        for shape in shapes {
            let times = stride(from: 0.0, to: shape.seconds, by: 0.5).map { shape.recording.wallClock(atOffset: $0) }
            guard let span = shape.recording.wallSpan(audioSeconds: shape.seconds) else { XCTFail(shape.name); continue }
            XCTAssertLessThan(abs(span.start.timeIntervalSince(times.min()!)), 0.05, shape.name)
            XCTAssertLessThan(abs(span.end.timeIntervalSince(times.max()!)), 0.55, shape.name)
            let bursts = shape.recording.bursts(audioSeconds: shape.seconds)
            XCTAssertEqual(bursts.first?.audioStart, 0)
            XCTAssertEqual(bursts.last?.audioEnd, shape.seconds)
            for burst in bursts {
                XCTAssertGreaterThan(burst.wallEnd, burst.wallStart, shape.name)
                XCTAssertLessThan(abs(burst.wallEnd.timeIntervalSince(shape.recording.wallClock(atOffset: burst.audioEnd - 0.001))), 0.05, shape.name)
            }
        }
        XCTAssertEqual(setBack(30).recording.bursts(audioSeconds: 80).map(\.audioStart), [0, 40])
        XCTAssertEqual(gap.recording.bursts(audioSeconds: 100).map(\.audioStart), [0, 50])
    }

    func testPlaybackStopsWhereTheSelectionEnds() throws {
        func play(_ shape: Shape, _ from: Double, _ to: Double?) -> [Double]? {
            let found = shape.recording.playback(from: start.addingTimeInterval(from), through: to.map { start.addingTimeInterval($0) }, audioSeconds: shape.seconds)
            return found.map { [$0.start, $0.stop].compactMap { $0.map { ($0 * 10).rounded() / 10 } } }
        }
        XCTAssertEqual(play(steady, 10, 20), [10, 20])
        XCTAssertEqual(play(steady, 10, nil), [10])
        XCTAssertEqual(play(steady, 10, 10.5), [10, 10.5])
        XCTAssertEqual(play(gap, 60, 80), [50, 57])
        XCTAssertNil(play(gap, 55, 70), "nothing to hear")
        XCTAssertEqual(play(drift, 20, 24), [14.4, 17.6])
        XCTAssertEqual(play(step, 19, 30), [20.3, 31.3])
        // In the second part first, then in the first part: never a stop before the start.
        XCTAssertEqual(play(setBack(30), 4_015, 4_030), [15, 30])
        XCTAssertNil(play(steady, 500, nil))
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
}
