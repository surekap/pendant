import Domain
import Foundation
import XCTest

/// The rows of section 6.7 of the design. Each change is also done twice: the second time must change nothing.
final class PhoneMergeTests: XCTestCase {
    private let noon = Date(timeIntervalSince1970: 1_000_000)

    private func recording(_ change: (inout LibraryRecording) -> Void = { _ in }) -> LibraryRecording {
        var recording = LibraryRecording(title: "Old", source: .pendant(deviceName: "Pendant"))
        recording.transcriptSegments = [TranscriptSegment(startTime: 0, endTime: 1, text: "a", speaker: "Speaker 1")]
        change(&recording)
        return recording
    }

    private func apply(_ edit: PhoneEdit, to start: LibraryRecording, macEditedAt: Date? = nil,
                       file: StaticString = #filePath, line: UInt = #line) -> (LibraryRecording, ChangeResult) {
        let change = PhoneChange(recordingID: start.id, madeAt: noon, edit: edit)
        var once = start
        let result = PhoneMerge.apply(change, to: &once, macEditedAt: macEditedAt)
        var twice = once
        _ = PhoneMerge.apply(change, to: &twice, macEditedAt: macEditedAt)
        XCTAssertEqual(once, twice, "the same change again", file: file, line: line)
        return (once, result)
    }

    func testTitle() {
        var (made, result) = apply(.title(old: "Old", new: "New"), to: recording())
        XCTAssertEqual(made.title, "New"); XCTAssertEqual(made.notes, ""); XCTAssertEqual(result, .applied)

        (made, result) = apply(.title(old: "Old", new: "Phone"), to: recording { $0.title = "Mac"; $0.notes = "n" }, macEditedAt: noon.addingTimeInterval(-60))
        XCTAssertEqual(made.title, "Phone"); XCTAssertEqual(made.notes, "n\nOther title: Mac"); XCTAssertEqual(result, .merged)

        (made, result) = apply(.title(old: "Old", new: "Phone"), to: recording { $0.title = "Mac" }, macEditedAt: noon.addingTimeInterval(60))
        XCTAssertEqual(made.title, "Mac"); XCTAssertEqual(made.notes, "Other title: Phone"); XCTAssertEqual(result, .merged)

        (made, _) = apply(.title(old: "Old", new: "Phone"), to: recording { $0.title = "From the summary" })
        XCTAssertEqual(made.title, "Phone", "nobody typed the Mac's title"); XCTAssertEqual(made.notes, "Other title: From the summary")
    }

    func testNotes() {
        var (made, result) = apply(.notes(old: "", new: "a"), to: recording())
        XCTAssertEqual(made.notes, "a"); XCTAssertEqual(result, .applied)
        (made, result) = apply(.notes(old: "a", new: ""), to: recording { $0.notes = "a" })
        XCTAssertEqual(made.notes, ""); XCTAssertEqual(result, .applied)
        (made, result) = apply(.notes(old: "a", new: "phone"), to: recording { $0.notes = "mac" })
        XCTAssertEqual(made.notes, "mac\n\n--- From the iPhone ---\nphone"); XCTAssertEqual(result, .merged)
        (made, result) = apply(.notes(old: "a", new: ""), to: recording { $0.notes = "mac" })
        XCTAssertEqual(made.notes, "mac"); XCTAssertEqual(result, .merged)
    }

    /// Several edits that waited on the iPhone, after something changed on the Mac.
    func testWaitingNotesDoNotRepeatText() {
        var made = recording { $0.notes = "mac" }
        for (old, new) in [("", "one"), ("one", "one two"), ("one two", "one two three")] { made = apply(.notes(old: old, new: new), to: made).0 }
        XCTAssertEqual(made.notes, "mac\n\n--- From the iPhone ---\none two three")

        let mark = "mac\n\n--- From the iPhone ---\n"
        made = apply(.notes(old: "one two", new: "one"), to: recording { $0.notes = mark + "one two" }).0
        XCTAssertEqual(made.notes, mark + "one")
        made = apply(.notes(old: "one", new: "six"), to: recording { $0.notes = mark + "one two" }).0
        XCTAssertEqual(made.notes, mark + "one two\n\n--- From the iPhone ---\nsix", "another block that only begins with the old text")

        made = apply(.title(old: "Old", new: "Phone"), to: recording { $0.title = "Mac"; $0.notes = "n" }).0
        let (after, result) = apply(.notes(old: "n", new: "n more"), to: made)
        XCTAssertEqual(after.notes, "n more\nOther title: Mac"); XCTAssertEqual(result, .applied)
    }

    /// After a new transcription, "Speaker 1" can be another person.
    func testANameForALabelOfAnOlderTranscript() {
        func name(seen: Date?, changed: Date?) -> (LibraryRecording, ChangeResult) {
            var made = recording { $0.speakersChangedAt = changed }
            let result = PhoneMerge.apply(PhoneChange(recordingID: made.id, seenUpdatedAt: seen, edit: .speakerName(label: "Speaker 1", old: nil, new: "Anna")), to: &made, macEditedAt: nil)
            return (made, result)
        }
        for (made, result) in [name(seen: noon.addingTimeInterval(-1), changed: noon), name(seen: nil, changed: noon)] {
            XCTAssertEqual(result, .merged); XCTAssertEqual(made.speakerNames, [:]); XCTAssertEqual(made.notes, "Name for Speaker 1 in an earlier transcript: Anna")
        }
        for (made, result) in [name(seen: noon, changed: noon), name(seen: nil, changed: nil)] {
            XCTAssertEqual(result, .applied); XCTAssertEqual(made.speakerNames, ["Speaker 1": "Anna"]); XCTAssertEqual(made.notes, "")
        }
        let (gone, result) = apply(.speakerName(label: "Speaker 9", old: nil, new: "Anna"), to: recording())
        XCTAssertEqual(result, .merged); XCTAssertEqual(gone.speakerNames, [:]); XCTAssertTrue(gone.notes.contains("Anna"))
    }

    func testWhenLabelsChangeTheirMeaning() {
        func line(_ text: String, _ speaker: String?) -> TranscriptSegment { TranscriptSegment(startTime: 0, endTime: 1, text: text, speaker: speaker) }
        let a = line("a", "Speaker 1"), b = line("b", "Speaker 2")
        var made = recording { $0.transcriptSegments = [] }
        made.setTranscript(MarkedTranscript(lines: [a, b]), heard: nil)
        XCTAssertNil(made.speakersChangedAt, "the first transcript")
        made.setTranscript(MarkedTranscript(lines: [a, b, line("c", "Speaker 3")]), heard: nil)
        XCTAssertNil(made.speakersChangedAt, "only more lines")
        var other = made
        other.setTranscript(MarkedTranscript(lines: [line("a", "Speaker 1"), line("b", "Speaker 2")]), heard: nil)
        XCTAssertNotNil(other.speakersChangedAt, "transcribed again")
        var moved = a
        moved.speaker = "Speaker 2"
        made.setTranscript(MarkedTranscript(lines: [moved, b]), heard: nil)
        XCTAssertNotNil(made.speakersChangedAt)
    }

    func testAVersionIsTheSameAfterAFile() throws {
        for n in 0..<1_000 {
            let date = Date(timeIntervalSinceReferenceDate: 800_000_000.123 + Double(n) * 0.7371)
            let read = try PhoneLink.decoder.decode([Date].self, from: PhoneLink.encoder.encode([date]))[0]
            XCTAssertTrue(recording { $0.updatedAt = date }.isVersion(of: read))
        }
        XCTAssertFalse(recording { $0.updatedAt = noon }.isVersion(of: noon.addingTimeInterval(0.01)))
    }

    func testTags() {
        let (made, result) = apply(.tags(added: ["phone", "both"], removed: ["old"]), to: recording { $0.tags = ["old", "mac", "both"] })
        XCTAssertEqual(made.tags, ["mac", "both", "phone"]); XCTAssertEqual(result, .applied)
    }

    func testSpeakerName() {
        let label = "Speaker 1"
        var (made, result) = apply(.speakerName(label: label, old: nil, new: " A "), to: recording())
        XCTAssertEqual(made.speakerNames, [label: "A"]); XCTAssertEqual(result, .applied)
        (made, result) = apply(.speakerName(label: label, old: "A", new: nil), to: recording { $0.speakerNames = [label: "A"] })
        XCTAssertEqual(made.speakerNames, [:]); XCTAssertEqual(result, .applied)

        let mac = recording { $0.speakerNames = [label: "Mac"] }
        (made, result) = apply(.speakerName(label: label, old: nil, new: "Phone"), to: mac, macEditedAt: noon.addingTimeInterval(-1))
        XCTAssertEqual(made.speakerNames, [label: "Phone"]); XCTAssertEqual(made.notes, "Other name for Speaker 1: Mac"); XCTAssertEqual(result, .merged)
        (made, result) = apply(.speakerName(label: label, old: nil, new: "Phone"), to: mac, macEditedAt: noon.addingTimeInterval(1))
        XCTAssertEqual(made.speakerNames, [label: "Mac"]); XCTAssertEqual(made.notes, "Other name for Speaker 1: Phone"); XCTAssertEqual(result, .merged)

        (made, result) = apply(.speakerName(label: label, old: nil, new: "Phone"), to: recording { $0.speakerNames = [label: "Guess"]; $0.guessedSpeakerLabels = [label] })
        XCTAssertEqual(made.speakerNames, [label: "Phone"]); XCTAssertEqual(made.notes, ""); XCTAssertEqual(made.guessedSpeakerLabels, []); XCTAssertEqual(result, .applied)
    }

    func testTaskAddedChangedAndRemoved() {
        let old = ActionItem(text: "Call")
        var (made, result) = apply(.task(old: nil, new: old), to: recording())
        XCTAssertEqual(made.actionItems.map(\.text), ["Call"]); XCTAssertEqual(result, .applied)
        XCTAssertEqual(made.actionItems[0].recordingID, made.id, "the Mac finds the recording by it")
        XCTAssertNotNil(made.actionItems[0].editedFrom, "a new summary keeps it")

        let start = recording { $0.actionItems = [old, ActionItem(text: "Other")] }
        var new = old
        new.state = .completed
        (made, result) = apply(.task(old: old, new: new), to: start)
        XCTAssertEqual(made.actionItems.map(\.state), [.completed, .open]); XCTAssertEqual(result, .applied)
        (made, result) = apply(.task(old: old, new: nil), to: start)
        XCTAssertEqual(made.actionItems.map(\.text), ["Other"]); XCTAssertEqual(result, .applied)
        // The same task after a new summary.
        (made, result) = apply(.task(old: old, new: new), to: recording { $0.actionItems = [ActionItem(text: "Call")] })
        XCTAssertEqual(made.actionItems.map(\.state), [.completed]); XCTAssertEqual(result, .applied)
    }

    func testTaskChangedOnBothKeepsBoth() {
        let old = ActionItem(text: "Call")
        var mac = old, phone = old
        mac.text = "Call on Monday"; phone.text = "Call on Friday"
        let start = recording { $0.actionItems = [mac] }
        var (made, result) = apply(.task(old: old, new: phone), to: start)
        XCTAssertEqual(made.actionItems.map(\.text), ["Call on Monday", "Call on Friday"]); XCTAssertEqual(result, .merged)
        XCTAssertEqual(Set(made.actionItems.map(\.id)).count, 2)
        (made, result) = apply(.task(old: old, new: nil), to: start)
        XCTAssertEqual(made.actionItems.map(\.text), ["Call on Monday"]); XCTAssertEqual(result, .merged)
        (made, result) = apply(.task(old: old, new: phone), to: recording())
        XCTAssertEqual(made.actionItems.map(\.text), ["Call on Friday"], "removed on the Mac, changed on the iPhone"); XCTAssertEqual(result, .merged)
    }
}
