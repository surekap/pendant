import XCTest
@testable import Domain

final class MarkedTranscriptTests: XCTestCase {
    private func line(_ start: TimeInterval, _ end: TimeInterval, _ text: String = "x", _ speaker: String? = nil) -> TranscriptSegment {
        TranscriptSegment(startTime: start, endTime: end, text: text, speaker: speaker)
    }

    func testEachPieceOfACutGetsTheMarksOfItsLines() {
        let lines = [line(0, 2, "a", "Speaker 1"), line(2, 4, "b", "Speaker 2"), line(10, 12, "c", "Speaker 2"), line(12, 14, "d", "Speaker 3")]
        let all = MarkedTranscript(lines: lines, hidden: [lines[1].id, lines[3].id], names: ["Speaker 1": "Anna", "Speaker 2": "Bo", "Speaker 3": "Cleo"],
                                   prints: ["Speaker 1": [1], "Speaker 2": [2], "Speaker 3": [3]], guessed: ["Speaker 3"])
        let pieces = all.cut(at: [TranscriptCut(time: 10, audioOffset: 9)])
        XCTAssertEqual(pieces[0].hidden, [lines[1].id])
        XCTAssertEqual(pieces[0].names, ["Speaker 1": "Anna", "Speaker 2": "Bo"])
        XCTAssertEqual(pieces[0].guessed, [])
        XCTAssertEqual(pieces[1].hidden, [lines[3].id])
        XCTAssertEqual(pieces[1].names, ["Speaker 2": "Bo", "Speaker 3": "Cleo"])
        XCTAssertEqual(pieces[1].prints, ["Speaker 2": [2], "Speaker 3": [3]])
        XCTAssertEqual(pieces[1].guessed, ["Speaker 3"])
        XCTAssertEqual(pieces[1].lines.map(\.startTime), [1, 3])
    }

    func testAMergeNeverSharesALabelByAccident() {
        let a = MarkedTranscript(lines: [line(0, 1, "a1", "Speaker 1"), line(1, 2, "a2", "Speaker 2")], names: ["Speaker 1": "Anna"], prints: ["Speaker 1": [1]])
        let b = MarkedTranscript(lines: [line(0, 1, "b1", "Speaker 1"), line(1, 2, "b2", "Speaker 2"), line(2, 3, "b3")],
                                 names: ["Speaker 1": "Bo", "Speaker 2": "Anna"], prints: ["Speaker 1": [2]], guessed: ["Speaker 1"])
        var hiding = b
        hiding.hidden = [b.lines[0].id]
        let joined = MarkedTranscript.joined([(a, 0), (hiding, 100)])
        XCTAssertEqual(joined.lines.map(\.speaker), ["Speaker 1", "Speaker 2", "Speaker 3", "Speaker 4", nil])
        XCTAssertEqual(joined.lines.map(\.startTime), [0, 1, 100, 101, 102])
        XCTAssertEqual(joined.names, ["Speaker 1": "Anna", "Speaker 3": "Bo", "Speaker 4": "Anna"])
        XCTAssertEqual(joined.prints, ["Speaker 1": [1], "Speaker 3": [2]])
        XCTAssertEqual(joined.guessed, ["Speaker 3"])
        XCTAssertEqual(joined.hidden, [b.lines[0].id])
    }

    func testAMergeOfThreeKeepsCounting() {
        let one = MarkedTranscript(lines: [line(0, 1, "a", "Speaker 1")])
        let two = MarkedTranscript(lines: [line(0, 1, "b", "Speaker 1")]), three = MarkedTranscript(lines: [line(0, 1, "c", "Speaker 1")])
        XCTAssertEqual(MarkedTranscript.joined([(one, 0), (two, 1), (three, 2)]).lines.map(\.speaker), ["Speaker 1", "Speaker 2", "Speaker 3"])
    }

    func testNewLinesAreAddedToWhatIsSavedNow() {
        let old = [line(0, 5, "one", "Speaker 1"), line(5, 10, "two", "Speaker 2"), line(95, 105, "cut off", "Speaker 1")]
        // During the run the user corrected a text, hid a line and named a voice.
        var saved = MarkedTranscript(lines: old, hidden: [old[1].id], names: ["Speaker 2": "Bo", "Speaker 9": "Gone"])
        saved.lines[0].text = "One."
        let spans = [SpeakerSpan(id: "A", start: 0, end: 5), SpeakerSpan(id: "B", start: 5, end: 10), SpeakerSpan(id: "B", start: 95, end: 110), SpeakerSpan(id: "C", start: 110, end: 120)]
        let result = saved.adding([line(95, 110, "whole"), line(110, 120, "new")], from: 90, spans: spans)
        XCTAssertEqual(result.lines.map(\.text), ["One.", "two", "whole", "new"])
        XCTAssertEqual(result.lines.map(\.speaker), ["Speaker 1", "Speaker 2", "Speaker 2", "Speaker 3"])
        XCTAssertEqual(result.hidden, [old[1].id])
        XCTAssertEqual(result.names, ["Speaker 2": "Bo"], "a name without lines must not go to a new voice")
        XCTAssertEqual(saved.adding([line(95, 110)], from: 90, spans: nil).lines.count, 3)
    }

    /// Reproduced: the line from 78 to 95 s was dropped, and the new text began at 90 s.
    func testALineThatCrossesTheStartOfTheNewPartStaysWithItsMarks() {
        let long = line(78, 95, "as the user corrected it", "Speaker 1")
        let saved = MarkedTranscript(lines: [line(0, 78, "a", "Speaker 2"), long, line(95, 100, "cut o")], names: ["Speaker 1": "Anna"])
        let start = saved.lines.tailStart(after: 100)
        XCTAssertEqual(start, 95, "where the last line that stays ends, so nothing is lost and nothing is written twice")
        let result = saved.adding([line(95, 104, "cut off by the end")], from: start, spans: nil)
        XCTAssertEqual(result.lines.map(\.text), ["a", "as the user corrected it", "cut off by the end"])
        XCTAssertEqual(result.lines[1], long)
        XCTAssertEqual(result.names, ["Speaker 1": "Anna"])
        XCTAssertEqual(saved.adding([], from: 90, spans: nil).lines.map(\.text), ["a", "as the user corrected it"], "also from another start")
    }

    func testWhereTheNewPartStarts() {
        XCTAssertEqual([line(0, 85), line(91, 99)].tailStart(after: 100), 90)
        XCTAssertEqual([line(0, 4)].tailStart(after: 6), 0, "a short recording is done again")
        XCTAssertEqual([TranscriptSegment]().tailStart(after: 100), 90)
        XCTAssertEqual([line(70, 92), line(91, 94), line(94, 99)].tailStart(after: 100), 94, "lines that overlap")
        // The last line reaches the end of the old audio, which can be the middle of a word: that second is heard again.
        XCTAssertEqual([line(70, 100)].tailStart(after: 100), 99)
    }

    func testHiddenTimeStaysHiddenInANewTranscript() {
        let old = [line(0, 10), line(10, 20), line(20, 30), line(30, 40)]
        let saved = MarkedTranscript(lines: old, hidden: [old[1].id, old[2].id])
        let new = [line(0, 11), line(11, 29), line(28, 33), line(26, 34), line(34, 40)]
        let result = saved.replaced(by: new, prints: [:])
        XCTAssertEqual(result.hidden, [new[1].id], "only lines that lie for more than half in hidden time")
    }

    func testConfirmedNamesFollowTheVoice() {
        let saved = MarkedTranscript(lines: [line(0, 1, "a", "Speaker 1"), line(1, 2, "b", "Speaker 2"), line(2, 3, "c", "Speaker 3")],
                                     names: ["Speaker 1": "Anna", "Speaker 2": "Bo", "Speaker 3": "Cleo"],
                                     prints: ["Speaker 1": [1, 0, 0], "Speaker 2": [0, 1, 0], "Speaker 3": [0, 0, 1]], guessed: ["Speaker 3"])
        let new = [line(0, 1, "b", "Speaker 1"), line(1, 2, "?", "Speaker 2"), line(2, 3, "c", "Speaker 3")]
        let result = saved.replaced(by: new, prints: ["Speaker 1": [0.1, 1, 0], "Speaker 2": [0.5, 0.5, 0.6], "Speaker 3": [0, 0, 1]])
        XCTAssertEqual(result.names, ["Speaker 1": "Bo"], "the label changed, the voice did not; a guess is not kept as a fact")
        XCTAssertEqual(result.guessed, [])
    }

    func testRecogniseGuessesOnlyForVoicesWithoutAName() {
        var transcript = MarkedTranscript(lines: [line(0, 1, "a", "Speaker 1"), line(1, 2, "b", "Speaker 2")], names: ["Speaker 1": "Anna"], prints: ["Speaker 1": [1, 0]])
        transcript.recognise(prints: ["Speaker 1": [0, 1], "Speaker 2": [0, 1]], people: ["Bo": [0, 1]])
        XCTAssertEqual(transcript.names, ["Speaker 1": "Anna", "Speaker 2": "Bo"])
        XCTAssertEqual(transcript.prints["Speaker 1"], [1, 0])
        XCTAssertEqual(transcript.guessed, ["Speaker 2"])
    }

    func testLinesFollowTheirMomentWhenAPageArrivesInTheMiddle() {
        let t = Date(timeIntervalSince1970: 1_700_000_000)
        func anchors(_ seconds: [Double]) -> [ClockAnchor] { seconds.enumerated().map { ClockAnchor(audioOffset: Double($0.offset) * 2, wallTime: t.addingTimeInterval($0.element)) } }
        let old = anchors([0, 2, 6, 8]), new = anchors([0, 2, 4, 6, 8])
        let lines = [line(0, 2), line(2, 5), line(6, 9)]
        let moved = ClockAnchor.move(lines, from: old, to: new)
        XCTAssertEqual(moved.map(\.startTime), [0, 2, 8])
        XCTAssertEqual(moved.map(\.endTime), [2, 7, 11])
        XCTAssertEqual(moved.map(\.id), lines.map(\.id))
        XCTAssertEqual(ClockAnchor.move(lines, from: old, to: anchors([0, 2])), lines, "a cut moves nothing")
        XCTAssertEqual(ClockAnchor.move(lines, from: anchors([0, 2]), to: anchors([0, 2, 6])), lines)
    }
}
