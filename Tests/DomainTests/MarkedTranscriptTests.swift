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

    // MARK: - Lines at the edge of a cut

    private func texts(_ lines: [TranscriptSegment], _ cuts: Double...) -> [[String]] {
        lines.cut(at: cuts.map { TranscriptCut(time: $0, audioOffset: $0) }).map { $0.map(\.text) }
    }

    func testALineGoesWithMostOfItsSound() {
        XCTAssertEqual(texts([line(10.4, 14)], 10.5, 13.5), [[], ["x"], []])
        XCTAssertEqual(texts([line(20.3, 25)], 21), [[], ["x"]])
        XCTAssertEqual(texts([line(20.3, 21.5)], 21), [["x"], []])
        XCTAssertEqual(texts([line(20, 22)], 21), [["x"], []], "an exact half stays where it starts")
        XCTAssertEqual(texts([line(0.1, 0.5)], 0.3), [["x"], []], "also with the rounding of numbers")
        XCTAssertEqual(texts([line(21, 21), line(20, 20)], 21), [["x"], ["x"]], "a line without length")
        XCTAssertEqual(texts([line(0, 30)], 2, 4), [[], [], ["x"]])
    }

    func testALineThatWasCutStaysInsideItsPiece() {
        let pieces = [line(8, 10.6, "a"), line(20.3, 25, "b"), line(26, 27, "c")].cut(at: [TranscriptCut(time: 10.5, audioOffset: 10.5), TranscriptCut(time: 21, audioOffset: 21)])
        XCTAssertEqual(pieces.map { $0.map(\.startTime) }, [[8], [], [0, 5]])
        XCTAssertEqual(pieces.map { $0.map(\.endTime) }, [[10.5], [], [4, 6]])
    }

    /// A cut at a line falls at the start of its page, a little before the line.
    func testAShortLineBeforeTheChosenLineGoesWithItsSound() {
        let cut = TranscriptCut(time: 60, audioOffset: 58.9)
        let pieces = [line(55, 59, "before"), line(59, 59.9, "yes"), line(60, 60.4, "chosen")].cut(at: [cut])
        XCTAssertEqual(pieces.map { $0.map(\.text) }, [["before"], ["yes", "chosen"]], "the sound of the short line is in the second piece")
    }

    func testALineGoesOnlyWhenMoreThanHalfOfItsSoundIsDeleted() {
        func piece(_ start: Double, _ end: Double, _ cuts: Double..., deleting: Int = 1) -> Int? {
            [line(start, end)].cut(at: cuts.map { TranscriptCut(time: $0, audioOffset: $0) }, deleting: deleting).firstIndex { !$0.isEmpty }
        }
        XCTAssertEqual(piece(10, 20, 13, 17), 0, "3, 4 and 3 s: a tie goes to the earlier piece")
        XCTAssertEqual(piece(10, 20, 12, 18), 1)
        XCTAssertEqual(piece(10, 14, 10.5, 13.5), 1)
        XCTAssertEqual(piece(10, 20, 12, 16), 2, "the later piece has more")
        XCTAssertEqual(piece(10, 20, 12, 17), 0 + 2, "exactly half is not more than half")
        XCTAssertEqual(piece(10, 20, 10, 15), 2, "also when the line starts in the deleted sound")
        XCTAssertEqual(piece(10, 20, 15, deleting: 0), 1)
        XCTAssertEqual(piece(10, 20, 15.1, deleting: 0), 0)
        XCTAssertEqual(piece(10, 20, 15, deleting: 1), 0)
        XCTAssertEqual(piece(13, 13, 12, 18), 1, "a line without length goes with its moment")
        XCTAssertEqual(piece(18, 18, 12, 18), 2)
        XCTAssertEqual(piece(10, 20, deleting: 0), 0, "the whole recording")
        XCTAssertEqual(texts([line(10, 20)], 13, 17), [[], ["x"], []], "a cut without a delete keeps its rule")
        let stays = [line(10, 20)].cut(at: [13, 17].map { TranscriptCut(time: $0, audioOffset: $0) }, deleting: 1)[0]
        XCTAssertEqual(stays.map(\.endTime), [13])
    }

    func testTheTextIsDividedAsItIsSavedNow() throws {
        let lines = [line(0, 5, "a", "Speaker 1"), line(12, 14, "b", "Speaker 1"), line(20, 25, "c", "Speaker 2")]
        var shown = LibraryRecording(title: "Old", source: .systemAudio, mediaRelativePath: "x.m4a", startedAt: Date(timeIntervalSince1970: 0), endedAt: Date(timeIntervalSince1970: 60))
        shown.transcriptSegments = lines
        let audio = StretchAudio(seconds: 60)
        func plan(_ from: Double, _ to: Double) -> StretchPlan? {
            let selection = DateInterval(start: Date(timeIntervalSince1970: from), end: Date(timeIntervalSince1970: to))
            guard case .plan(let plan) = shown.plan(for: selection, audio: audio) else { return nil }
            return plan
        }
        func cuts(_ times: Double...) -> [TranscriptCut] { times.map { TranscriptCut(time: $0, audioOffset: $0) } }
        // While the dialog was open the user edited a line, hid one and named a voice.
        var now = shown
        now.title = "New"
        now.notes = "note"
        now.tags = ["tag"]
        now.transcriptSegments[2].text = "C"
        now.hiddenSegmentIDs = [lines[2].id]
        now.speakerNames = ["Speaker 2": "Bo"]
        let first = try XCTUnwrap(plan(0, 10)), middle = try XCTUnwrap(plan(10, 16))

        var parts = [now, LibraryRecording(title: "r", source: .systemAudio)]
        try parts.divideText(cutAt: cuts(10), deleting: first, shown: shown)
        XCTAssertEqual(parts.map { $0.transcriptSegments.map(\.text) }, [["a"], ["b", "C"]])
        XCTAssertEqual(parts[1].hiddenSegmentIDs, [lines[2].id])
        XCTAssertEqual(parts[1].speakerNames, ["Speaker 2": "Bo"])
        XCTAssertEqual(parts.map(\.title), ["New", "New"])
        XCTAssertEqual(parts.map(\.notes), ["", "note"])
        XCTAssertEqual(parts.map(\.tags), [["tag"], ["tag"]])

        let three = [now, LibraryRecording(title: "r", source: .systemAudio), LibraryRecording(title: "s", source: .systemAudio)]
        parts = three
        try parts.divideText(cutAt: cuts(10, 16), deleting: middle, shown: shown)
        XCTAssertEqual(parts.map { $0.transcriptSegments.map(\.text) }, [["a"], ["b"], ["C"]])
        XCTAssertEqual(parts.map(\.notes), ["note", "", ""], "the first piece that is left has them already")
        parts = three
        try parts.divideText(cutAt: cuts(10, 16))
        XCTAssertEqual(parts.map(\.title), ["New", "r", "s"])
        XCTAssertEqual(parts.map(\.tags), [["tag"], ["tag"], ["tag"]])

        // A line came into the stretch, or the lines are new ones.
        for change in [{ $0.append(TranscriptSegment(startTime: 11, endTime: 12, text: "late")) },
                       { $0 = $0.map { TranscriptSegment(startTime: $0.startTime, endTime: $0.endTime, text: $0.text) } },
                       { $0.remove(at: 1) }] as [(inout [TranscriptSegment]) -> Void] {
            parts = three
            change(&parts[0].transcriptSegments)
            XCTAssertFalse(middle.takesTheLines(of: shown, in: parts[0], grownAt: nil))
            XCTAssertThrowsError(try parts.divideText(cutAt: cuts(10, 16), deleting: middle, shown: shown)) { XCTAssertEqual($0 as? CutTextError, .linesChanged) }
        }
        // Text outside the stretch is not what the user confirmed, and may change.
        parts = three
        parts[0].transcriptSegments.append(line(40, 42, "later"))
        XCTAssertTrue(middle.takesTheLines(of: shown, in: parts[0], grownAt: nil))
        XCTAssertThrowsError(try parts.divideText(cutAt: cuts(10))) { XCTAssertEqual($0 as? CutTextError, .notThePieces) }
        XCTAssertEqual(CutTextError.partsProblem(deleting: true),
                       "Nothing was deleted, but the recording is now in parts. All its notes and text are still on the first part. Do not delete that part before you copy them.")
        // New sound after the end that the user saw.
        let toTheEnd = try XCTUnwrap(plan(18, 60))
        var grown = shown
        grown.transcriptSegments.append(line(61, 70, "new"))
        XCTAssertTrue(toTheEnd.takesTheLines(of: shown, in: grown, grownAt: 60))
        XCTAssertFalse(toTheEnd.takesTheLines(of: shown, in: grown, grownAt: nil))
    }

    func testNoLineIsLostOrDoubled() {
        var lines: [TranscriptSegment] = [], at = 0.0
        for n in 0..<200 {
            let length = Double(n % 7) * 0.9
            lines.append(line(at, at + length, "\(n)"))
            at += length + (n % 3 == 0 ? 0.4 : -0.1 * Double(n % 2))
        }
        for from in stride(from: 0.5, to: 500, by: 3.7) {
            let cuts = [from, from + 1, from + 8.3].map { TranscriptCut(time: $0, audioOffset: $0) }
            let pieces = lines.cut(at: cuts)
            XCTAssertEqual(pieces.flatMap { $0 }.map(\.id), lines.map(\.id))
            for deleted in 0...3 { XCTAssertEqual(lines.cut(at: cuts, deleting: deleted).flatMap { $0 }.map(\.id).sorted { $0.uuidString < $1.uuidString }, lines.map(\.id).sorted { $0.uuidString < $1.uuidString }) }
            for (index, piece) in pieces.enumerated() where index < cuts.count {
                let length = cuts[index].audioOffset - (index == 0 ? 0 : cuts[index - 1].audioOffset)
                XCTAssertTrue(piece.allSatisfy { $0.endTime <= length + 0.0001 }, "\(from)")
            }
        }
    }

    func testTheEnglishLineAndTheMarksGoWithTheirLine() {
        var lines = [line(0, 5, "eins", "Speaker 1"), line(20.3, 25, "zwei", "Speaker 2"), line(26, 27, "drei", "Speaker 2")]
        lines[1].language = "de"
        var recording = LibraryRecording(title: "r", source: .imported)
        recording.transcriptSegments = lines
        recording.hiddenSegmentIDs = [lines[1].id]
        recording.speakerNames = ["Speaker 2": "Bo"]
        recording.englishSegments = [("one", 0), ("two", 1)].map { text, index in
            TranscriptSegment(id: lines[index].id, startTime: lines[index].startTime, endTime: lines[index].endTime, text: text, speaker: lines[index].speaker, language: "en")
        }
        let pieces = recording.text(cutAt: [TranscriptCut(time: 21, audioOffset: 21)])
        XCTAssertEqual(pieces.map { $0.transcript.lines.map(\.text) }, [["eins"], ["zwei", "drei"]])
        XCTAssertEqual(pieces.map { $0.english.map(\.text) }, [["one"], ["two"]])
        guard let english = pieces[1].english.first else { return }
        XCTAssertEqual([english.startTime, english.endTime], [0, 4])
        XCTAssertEqual(english.id, lines[1].id)
        XCTAssertEqual(english.language, "en")
        XCTAssertEqual(english.speaker, "Speaker 2")
        XCTAssertEqual(pieces[1].transcript.hidden, [lines[1].id])
        XCTAssertEqual(pieces[1].transcript.names, ["Speaker 2": "Bo"])
        XCTAssertEqual(pieces[1].transcript.lines[0].language, "de")
    }

    func testNotesAndTasksMoveToWhatIsLeft() {
        let task = ActionItem(text: "Call", owner: "Bo", state: .completed, sourceSegmentID: UUID(), editedFrom: "call", sentToReminders: true)
        var old = LibraryRecording(title: "Plan", source: .imported, notes: "note", tags: ["work"], actionItems: [task], decisions: ["yes"], openQuestions: ["when?"])
        var left = LibraryRecording(title: "Pendant recording", source: .imported)
        left.takeNotes(from: &old)
        XCTAssertEqual(left.title, "Plan")
        XCTAssertEqual(left.notes, "note")
        XCTAssertEqual(left.tags, ["work"])
        XCTAssertEqual(left.decisions, ["yes"])
        XCTAssertEqual(left.openQuestions, ["when?"])
        XCTAssertEqual(left.actionItems, [ActionItem(id: task.id, text: "Call", owner: "Bo", state: .completed, recordingID: left.id,
                                                      sourceSegmentID: task.sourceSegmentID, editedFrom: "call", sentToReminders: true)])
        XCTAssertEqual(old.notes + old.decisions.joined() + old.openQuestions.joined(), "", "they are not in the library twice")
        XCTAssertEqual(old.actionItems, [])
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
