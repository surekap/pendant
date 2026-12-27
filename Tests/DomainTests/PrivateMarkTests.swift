import Domain
import Foundation
import XCTest

final class PrivateMarkTests: XCTestCase {
    private func recording(_ tags: String...) -> LibraryRecording { LibraryRecording(title: "T", source: .imported, tags: tags) }

    func testTheMarkInAnyCase() {
        for tag in ["Private", "private", "PRIVATE", " Private "] { XCTAssertTrue(recording("a", tag).isPrivate, tag) }
        for tag in ["Privat", "Private equity", ""] { XCTAssertFalse(recording(tag).isPrivate, tag) }
        XCTAssertEqual(recording("a", "PRIVATE", "b").visibleTags, ["a", "b"])
    }

    func testTheSwitchChangesOnlyTheMark() {
        var one = recording("a", "private", "Private")
        one.setPrivate(false)
        XCTAssertEqual(one.tags, ["a"])
        one.setPrivate(true)
        one.setPrivate(true)
        XCTAssertEqual(one.tags, ["a", "Private"])
    }

    func testTheFieldForTagsKeepsTheMark() {
        var one = recording("a", "private")
        one.setTags(["b", "c"])
        XCTAssertEqual(one.tags, ["b", "c", "private"])
        one.setTags([])
        XCTAssertTrue(one.isPrivate)
        var other = recording("a")
        other.setTags(["PRIVATE", "b"])
        XCTAssertEqual(other.tags, ["b", "Private"])
    }

    func testEditsNeitherLoseNorBringBackTheMark() {
        // The iPhone sets the mark while the owner types a tag on the Mac.
        let shared = recording("a"), marked = recording("a", "Private")
        var typed = shared
        typed.setTags(["a", "b"])
        let kept = RecordingEdits(typed).applied(to: marked, since: RecordingEdits(shared))
        XCTAssertEqual(Set(kept.tags), ["a", "b", "Private"])
        // The switch removes it while the page still has an older copy.
        var older = marked
        older.setTags(["a", "b"])
        XCTAssertEqual(RecordingEdits(older).applied(to: shared, since: RecordingEdits(marked)).tags, ["a", "b"])
        XCTAssertEqual(RecordingEdits(shared), RecordingEdits(marked))
    }

    func testTheTagsOfAMergeKeepTheMarkOneTime() {
        XCTAssertEqual(LibraryRecording.joinedTags(of: [recording("a", "x"), recording("A", "private"), recording("Private", "b")]), ["a", "x", "b", "Private"])
        XCTAssertEqual(LibraryRecording.joinedTags(of: [recording("a"), recording("b")]), ["a", "b"])
    }

    private func apply(_ edit: PhoneEdit, to recording: inout LibraryRecording, mayShare: Bool = true) -> ChangeResult {
        PhoneMerge.apply(PhoneChange(recordingID: recording.id, edit: edit), to: &recording, macEditedAt: nil, mayShare: mayShare)
    }

    func testTheSwitchOfTheIPhone() {
        var one = recording("a", "PRIVATE")
        let off = PhoneEdit.privateMark(false, on: one)
        XCTAssertEqual(apply(off, to: &one, mayShare: false), .merged)
        XCTAssertEqual(one.tags, ["a", "PRIVATE"])
        XCTAssertEqual(apply(off, to: &one), .applied)
        XCTAssertEqual(one.tags, ["a"])
        XCTAssertEqual(apply(.privateMark(true, on: one), to: &one, mayShare: false), .applied)
        XCTAssertEqual(one.tags, ["a", "Private"])
    }

    /// The other tags of the same change are done also when the mark stays.
    func testOnlyTheMarkWaits() {
        var one = recording("a", "Private")
        XCTAssertEqual(apply(.tags(added: ["b"], removed: ["a", "private"]), to: &one, mayShare: false), .merged)
        XCTAssertEqual(Set(one.tags), ["b", "Private"])
        XCTAssertEqual(apply(.tags(added: [], removed: ["b"]), to: &one, mayShare: false), .applied)
        XCTAssertEqual(one.tags, ["Private"])
    }

    func testAMarkForAMergedPartGoesToTheHolder() {
        var holder = recording("a")
        _ = PhoneMerge.applyToHolder(PhoneChange(recordingID: UUID(), edit: .tags(added: ["private"], removed: [])), &holder)
        XCTAssertTrue(holder.isPrivate)
        _ = PhoneMerge.applyToHolder(PhoneChange(recordingID: UUID(), edit: .tags(added: [], removed: ["private"])), &holder)
        XCTAssertTrue(holder.isPrivate)
    }
}
