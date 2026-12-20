import Domain
import Foundation
import XCTest

/// The rows of section 6.7 of the design. Each change is also done twice: the second time must change nothing.
final class PhoneMergeTests: XCTestCase {
    private let noon = Date(timeIntervalSince1970: 1_000_000)

    private func recording(_ change: (inout LibraryRecording) -> Void = { _ in }) -> LibraryRecording {
        var recording = LibraryRecording(title: "Old", source: .pendant(deviceName: "Pendant"))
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
