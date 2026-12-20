import Domain
import Foundation
import XCTest
@testable import PendantKit

final class PhoneChangeLogTests: XCTestCase {
    private var root: URL!
    private var store: LocalLibraryStore!
    private var recording: LibraryRecording!
    private final class Deleted: @unchecked Sendable { var ids: [UUID] = [], problem: String? }
    private let deleted = Deleted()

    override func setUp() async throws {
        root = try PageFixtures.makeRoot("PhoneChanges")
        store = try LocalLibraryStore(rootURL: root)
        recording = LibraryRecording(title: "Old", source: .pendant(deviceName: "Pendant"))
        try await store.create(recording)
        try await store.create(LibraryRecording(title: "Other", source: .pendant(deviceName: "Pendant")))
    }

    private func log(_ disk: DiskFlush = .disk) -> PhoneChangeLog { PhoneChangeLog(store: store, libraryFolder: root, disk: disk) }

    private func send(_ changes: [PhoneChange], to log: PhoneChangeLog) async throws -> [ChangeResult] {
        try await log.apply(changes) { [store, deleted] recording in
            if let problem = deleted.problem { return .failed(problem) }
            deleted.ids.append(recording.id)
            do { try await store!.delete(id: recording.id); return .done(nil) } catch { return .failed("no") }
        }.map(\.result)
    }

    private func change(_ edit: PhoneEdit, at date: Date = Date()) -> PhoneChange { PhoneChange(recordingID: recording.id, madeAt: date, edit: edit) }
    /// As the iPhone has it, through the file and the wire.
    private func seen() throws -> LibraryRecording? {
        try PhoneSnapshot.make(root: root, imported: ImportedPages(), known: nil)?.recordings.first { $0.id == recording.id }
    }

    func testAChangeHasEffectOneTimeAlsoAfterARestart() async throws {
        let notes = change(.notes(old: "", new: "From the phone"))
        let first = try await send([notes], to: log())
        XCTAssertEqual(first, [.applied])
        try await store.update(id: recording.id) { $0.notes = "Changed later on the Mac" }
        let again = try await send([notes], to: log())
        XCTAssertEqual(again, [.alreadyApplied])
        XCTAssertEqual(try seen()?.notes, "Changed later on the Mac")
    }

    func testTheNewerTitleWins() async throws {
        let log = log(), now = Date()
        try await store.update(id: recording.id) { $0.title = "Mac" }
        await log.noteMacEdits([.title], of: recording.id, at: now)
        let older = try await send([change(.title(old: "Old", new: "Phone"), at: now.addingTimeInterval(-60))], to: log)
        XCTAssertEqual(older, [.merged])
        XCTAssertEqual(try seen()?.title, "Mac")
        XCTAssertEqual(try seen()?.notes, "Other title: Phone")
        let newer = try await send([change(.title(old: "Old", new: "Phone 2"), at: now.addingTimeInterval(60))], to: self.log())
        XCTAssertEqual(newer, [.merged])
        XCTAssertEqual(try seen()?.title, "Phone 2")
    }

    func testDeleteAfterOwnChangesWorksAndIsDoneOnce() async throws {
        let before = try XCTUnwrap(seen())
        let edits = [change(.title(old: "Old", new: "A")), change(.tags(added: ["x"], removed: []))]
        let delete = change(.delete(seenUpdatedAt: before.updatedAt, seenEndedAt: before.endedAt))
        let results = try await send(edits + [delete], to: log())
        XCTAssertEqual(results, [.applied, .applied, .applied])
        XCTAssertEqual(deleted.ids, [recording.id])
        let again = try await send([delete, change(.delete(seenUpdatedAt: before.updatedAt, seenEndedAt: nil)), change(.notes(old: "", new: "n"))], to: log())
        XCTAssertEqual(again, [.alreadyApplied, .alreadyApplied, .notFound])
        XCTAssertEqual(deleted.ids.count, 1)
    }

    func testDeleteOfARecordingThatChangedOnTheMacAsks() async throws {
        let log = log(), before = try XCTUnwrap(seen())
        try await store.update(id: recording.id) { $0.notes = "Mac" }
        let delete = change(.delete(seenUpdatedAt: before.updatedAt, seenEndedAt: nil))
        let first = try await send([change(.title(old: "Old", new: "A")), delete], to: log)
        XCTAssertEqual(first, [.applied, .needsDecision])
        XCTAssertEqual(deleted.ids, [])
        // The user looked again and still wants it gone.
        let second = try await send([change(.delete(seenUpdatedAt: XCTUnwrap(seen()).updatedAt, seenEndedAt: nil))], to: log)
        XCTAssertEqual(second, [.applied])
    }

    func testADeleteThatFailsCanBeTriedAgain() async throws {
        let delete = change(.delete(seenUpdatedAt: try XCTUnwrap(seen()).updatedAt, seenEndedAt: nil)), log = log()
        deleted.problem = "busy"
        let failed = try await send([delete], to: log)
        XCTAssertEqual(failed, [.failed])
        deleted.problem = nil
        let worked = try await send([delete], to: log)
        XCTAssertEqual(worked, [.applied])
    }

    func testWhatADeleteAnswers() async throws {
        let delete = change(.delete(seenUpdatedAt: try XCTUnwrap(seen()).updatedAt, seenEndedAt: nil)), log = log()
        let changed = try await log.apply([delete]) { _ in .changed }
        XCTAssertEqual(changed.map(\.result), [.needsDecision])
        var report = RecordingDeletion.Report()
        report.done = [recording.id]
        report.pagesKept = [recording.id]
        let text = try XCTUnwrap(report.message(for: .recording))
        let kept = try await log.apply([delete]) { [store] in
            try? await store!.delete(id: $0.id)
            return PhoneDeleteOutcome(isDone: true, message: text)
        }
        XCTAssertEqual(kept, [ChangeAnswer(id: delete.id, result: .merged, message: text)], "the person reads that the audio can come back")
        XCTAssertEqual(PhoneDeleteOutcome(isDone: true, message: nil), .done(nil))
        XCTAssertEqual(PhoneDeleteOutcome(isDone: false, message: "x"), .failed("x"))
    }

    func testTheListOfDeletedPagesIsOnTheDiskBeforeTheAnswer() async throws {
        final class Written: @unchecked Sendable { var names: [String] = [] }
        let written = Written(), list = root.appendingPathComponent(DeletedEncounterRegistry.fileName)
        try Data("{}".utf8).write(to: list)
        let log = log(DiskFlush(handOver: { _ in }, writeOut: { written.names.append($0.lastPathComponent) }))
        let delete = change(.delete(seenUpdatedAt: try XCTUnwrap(seen()).updatedAt, seenEndedAt: nil))
        let result = try await send([delete], to: log)
        XCTAssertEqual(result, [.applied])
        XCTAssertTrue(written.names.contains(DeletedEncounterRegistry.fileName))
    }

    func testADiskErrorIsNotConfirmedAndTheNextTryChangesNothingTwice() async throws {
        let broken = DiskFlush(handOver: { _ in throw POSIXError(.EIO) }, writeOut: { _ in throw POSIXError(.EIO) })
        try await store.update(id: recording.id) { $0.notes = "Mac" }
        let notes = change(.notes(old: "", new: "Phone"))
        let failed = try await send([notes], to: log(broken))
        XCTAssertEqual(failed, [.failed])
        let worked = try await send([notes], to: log())
        XCTAssertEqual(worked, [.merged])
        XCTAssertEqual(try seen()?.notes, "Mac\n\n\(PhoneMerge.notesMark)\nPhone")
    }

    func testAnUnreadableLibraryThrows() async throws {
        let log = log(), file = root.appendingPathComponent("library.json")
        let edits = [change(.delete(seenUpdatedAt: recording.updatedAt, seenEndedAt: nil)), change(.title(old: "Old", new: "A"))]
        try Data("broken".utf8).write(to: file)
        for edit in edits {
            do { _ = try await send([edit], to: log); XCTFail("answered") } catch {}
        }
        try FileManager.default.removeItem(at: file)
        for edit in edits {
            do { _ = try await send([edit], to: log); XCTFail("answered") } catch {}
        }
        XCTAssertEqual(deleted.ids, [])
    }
}
