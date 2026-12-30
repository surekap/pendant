import Domain
import Foundation
import XCTest
@testable import PendantKit

final class InboxImportTests: XCTestCase {
    private let id = UUID()
    private var library = URL(fileURLWithPath: "/")
    private var inbox: RecordingInbox!, store: LocalLibraryStore!, log: PhoneChangeLog!, work: InboxImport!

    override func setUpWithError() throws {
        library = try PageFixtures.makeRoot("InboxImport")
        try open()
    }
    override func tearDown() { try? FileManager.default.removeItem(at: library) }

    /// As after a start of the app.
    private func open() throws {
        inbox = RecordingInbox(libraryFolder: library)
        store = try LocalLibraryStore(rootURL: library)
        log = PhoneChangeLog(store: store, libraryFolder: library)
        work = InboxImport(inbox: inbox, store: store, log: log)
    }

    private func send(_ parts: [SoundPart]) async throws {
        let result = await inbox.store(try parts.map(MadeUpInbox.item))
        XCTAssertTrue(result.answer.pages.allSatisfy { $0.sha256 != nil })
    }
    private func row() async -> LibraryRecording? { await store.recording(id: id) }
    private func seconds(_ row: LibraryRecording?) -> Double? { row?.mediaRelativePath.flatMap { WAVInfo.seconds(of: library.appendingPathComponent($0)) } }
    private var tomorrow: Date { Date().addingTimeInterval(InboxImport.quiet + 60) }
    private func place() async throws -> String? { try await inbox.states(rows: Set(store.recordings().map(\.id))).first { $0.id == id }?.place }
    private func parts(_ count: Int) throws -> [SoundPart] { try MadeUpInbox.parts(count, of: id) }

    /// A transcription and a summary, as the app makes them.
    private func finishText(title: String? = "A talk") async throws {
        try await store.update(id: id) {
            $0.setTranscript(MarkedTranscript(lines: [TranscriptSegment(startTime: 0, endTime: 0.1, text: "Hello")]), heard: "en")
            $0.transcribedThrough = 0.4
            $0.processingState = .ready
            if let title { $0.title = title }
        }
        if let title { await log.noteGeneratedTitle(title, of: id) }
    }

    func testACompleteRecordingBecomesOneRow() async throws {
        try await send(parts(4))
        let result = await work.run()
        XCTAssertEqual(result, .init(created: [id]))
        let row = await row()
        XCTAssertEqual(row?.source, .imported)
        XCTAssertEqual(row?.deviceName, "Plaud")
        XCTAssertEqual(row?.title, "Plaud recording")
        XCTAssertEqual(row?.hasGeneratedTitle, true)
        XCTAssertEqual(row?.processingState, .captured)
        XCTAssertEqual(row?.startedAt, MadeUpSound.time(0).wall)
        XCTAssertEqual(row?.duration ?? 0, 0.4, accuracy: 0.001)
        XCTAssertEqual(row?.clockAnchors.count, 5)
        XCTAssertEqual(seconds(row) ?? 0, 0.4, accuracy: 0.001)
        let again = await work.run()
        XCTAssertEqual(again, .init())
        let place = try await place()
        XCTAssertEqual(place, "library")
    }

    func testAPartWithoutADeviceIsFromTheGlasses() async throws {
        try await send(MadeUpInbox.parts(1, of: id, device: nil))
        _ = await work.run()
        let row = await row()
        XCTAssertEqual(row?.device, "Glasses")
        XCTAssertEqual(row?.title, "Glasses recording")
    }

    func testAMissingPartWaits24Hours() async throws {
        let all = try parts(4)
        try await send([all[0], all[2], all[3], all[4]])
        var result = await work.run()
        XCTAssertEqual(result.created, [])
        XCTAssertEqual(result.nextLook?.timeIntervalSinceNow ?? 0, InboxImport.quiet, accuracy: 60)
        result = await work.run(now: tomorrow)
        XCTAssertEqual(result.created, [id])
        let row = await row()
        XCTAssertEqual(seconds(row) ?? 0, 0.3, accuracy: 0.001)
        // The gap is in the times and not in the sound.
        XCTAssertEqual(row?.wallClock(atOffset: 0.1).timeIntervalSince(row!.startedAt) ?? 0, 0.2, accuracy: 0.001)
    }

    func testLateSoundRepairsARecordingThatNobodyChanged() async throws {
        let all = try parts(6)
        try await send(Array(all[0..<4]))
        _ = await work.run(now: tomorrow)
        try await finishText()
        let old = await row()?.mediaRelativePath
        try await send(Array(all[4...]))
        let result = await work.run()
        XCTAssertEqual(result, .init(changed: [id], oldAudio: [old!]))
        let row = await row()
        XCTAssertEqual(seconds(row) ?? 0, 0.6, accuracy: 0.001)
        XCTAssertEqual(row?.processingState, .captured)
        XCTAssertEqual(row?.transcribedThrough, 0.4, "it only grew at its end")
        XCTAssertEqual(row?.transcriptSegments.map(\.text), ["Hello"])
        XCTAssertEqual(row?.title, "A talk")
    }

    func testLateSoundInTheMiddleMakesTheWholeTextAgain() async throws {
        let all = try parts(4)
        try await send([all[0], all[2], all[3], all[4]])
        _ = await work.run(now: tomorrow)
        try await finishText()
        try await send([all[1]])
        let result = await work.run()
        XCTAssertEqual(result.changed, [id])
        let row = await row()
        XCTAssertNil(row?.transcribedThrough)
    }

    func testWhatAPersonChangedIsNotTouched() async throws {
        let all = try parts(6)
        try await send(Array(all[0..<4]))
        _ = await work.run(now: tomorrow)
        try await finishText()
        try await store.update(id: id) { $0.notes = "Call the bank" }
        let before = await row()
        try await send(Array(all[4...]))
        var result = await work.run()
        XCTAssertEqual(result, .init())
        let same = await row()
        XCTAssertEqual(same, before)
        var state = try await inbox.states(rows: [id])[0]
        XCTAssertTrue(state.hasMoreSound)
        result = await work.run()
        XCTAssertEqual(result, .init())

        let old = try await work.addMoreSound(to: id)
        XCTAssertEqual(old, before?.mediaRelativePath)
        let after = await row()
        XCTAssertEqual(after?.notes, "Call the bank")
        XCTAssertEqual(seconds(after) ?? 0, 0.6, accuracy: 0.001)
        XCTAssertEqual(after?.processingState, .captured)
        state = try await inbox.states(rows: [id])[0]
        XCTAssertFalse(state.hasMoreSound)
    }

    func testARenameOnTheMacCountsAsAChange() async throws {
        let all = try parts(6)
        try await send(Array(all[0..<4]))
        _ = await work.run(now: tomorrow)
        try await store.update(id: id) { $0.title = "Mine" }
        try await send(Array(all[4...]))
        let result = await work.run()
        XCTAssertEqual(result.changed, [])
    }

    /// The app can stop between any two writes. The next start must give one row.
    func testACrashBetweenThePlanTheRowAndTheNote() async throws {
        try await send(parts(4))
        let numbers = [0, 1, 2, 3], sound = RecordingInbox.Sound(numbers: numbers, path: RecordingInbox.path(for: id, numbers: numbers))
        try await inbox.plan(sound, for: id, device: "Plaud", title: "Plaud recording")
        try open()
        var result = await work.run()
        XCTAssertEqual(result.created, [id], "the plan is there and the row is not")

        // Now the row is there, and the note still has only the plan.
        try await inbox.plan(sound, for: id, device: "Plaud", title: "Plaud recording")
        try open()
        let row = await row()
        result = await work.run()
        XCTAssertEqual(result, .init())
        let all = await store.recordings()
        XCTAssertEqual(all, [row])
        let place = try await place()
        XCTAssertEqual(place, "library")
    }

    func testARowThatAnOlderAppDeletedDoesNotComeBackAndKeepsItsParts() async throws {
        try await send(parts(4))
        _ = await work.run()
        try await store.setPrivate(true, id: id, root: library)
        _ = await work.run()
        try await store.delete(id: id)
        try open()
        var result = await work.run(now: tomorrow)
        XCTAssertEqual(result, .init())
        var place = try await place()
        XCTAssertEqual(place, "notInLibrary")
        let numbers = try await inbox.numbers(of: id)
        XCTAssertEqual(numbers.count, 5)

        try await work.importAgain(id)
        result = await work.run()
        XCTAssertEqual(result.created, [id])
        let row = await row()
        XCTAssertEqual(row?.isPrivate, true, "it was Private")
        place = try await self.place()
        XCTAssertEqual(place, "library")
    }

    func testTheDeviceComesBackAfterAnOlderAppSaved() async throws {
        try await send(parts(1))
        _ = await work.run()
        try await store.update(id: id) { $0.device = nil }
        _ = await work.run()
        let row = await row()
        XCTAssertEqual(row?.deviceName, "Plaud")
    }

    func testADeletionIsCompletedAfterACrash() async throws {
        try await send(parts(4))
        _ = await work.run()
        let audio = library.appendingPathComponent((await row()?.mediaRelativePath)!)
        try await inbox.mark(id, as: .deleted)
        try open()
        _ = await work.run()
        let row = await row()
        XCTAssertNil(row)
        XCTAssertFalse(FileManager.default.fileExists(atPath: audio.path))
        let numbers = try await inbox.numbers(of: id)
        XCTAssertEqual(numbers, [])
        // Late parts change nothing.
        let late = await inbox.store(try parts(4).map(MadeUpInbox.item))
        XCTAssertEqual(Set(late.answer.pages.map(\.problem)), ["deleted"])
        let result = await work.run(now: tomorrow)
        XCTAssertEqual(result, .init())
        do { try await work.importAgain(id); XCTFail("a deleted recording must not come back") } catch {}
    }

    func testADeletionGoesOnWhenTheStagedSoundCannotBeRemovedYet() async throws {
        try await send(parts(4))
        _ = await work.run()
        let trash = try StuckTrash(in: library)
        defer { trash.release() }
        try await inbox.mark(id, as: .deleted)
        _ = await work.run()
        XCTAssertTrue(FileManager.default.fileExists(atPath: MediaDeletion.journal(library).path), "the test did not reach the case")
        let row = await row()
        XCTAssertNil(row)
        let numbers = try await inbox.numbers(of: id)
        XCTAssertEqual(numbers, [], "the parts go in the same run")
    }

    func testDeletingOnlyTheAudioKeepsTheText() async throws {
        try await send(parts(4))
        _ = await work.run()
        try await finishText()
        try await inbox.mark(id, as: .textOnly)
        _ = await work.run()
        let row = await row()
        XCTAssertNil(row?.mediaRelativePath)
        XCTAssertEqual(row?.transcriptSegments.count, 1)
        XCTAssertEqual(row?.deviceName, "Plaud")
        let numbers = try await inbox.numbers(of: id)
        XCTAssertEqual(numbers, [])
        let place = try await place()
        XCTAssertEqual(place, "textOnly")
    }

    func testALibraryThatCannotBeReadChangesNothing() async throws {
        try await send(parts(4))
        let file = library.appendingPathComponent("library.json")
        try Data("{".utf8).write(to: file)
        var result = await work.run()
        XCTAssertEqual(result, .init(failed: 1))
        try FileManager.default.removeItem(at: file)
        result = await work.run()
        XCTAssertEqual(result.created, [id])
        // Its file is gone, but something was imported before.
        try FileManager.default.removeItem(at: file)
        try await send(MadeUpInbox.parts(1, of: UUID()))
        result = await work.run()
        XCTAssertEqual(result, .init(failed: 1))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testTheSoundIsMadeAgainFromTheSameParts() async throws {
        let all = try parts(6)
        try await send(Array(all[0..<4]))
        _ = await work.run(now: tomorrow)
        try await store.update(id: id) { $0.notes = "x" }
        try await send(Array(all[4...])) // they are not in the row
        _ = await work.run()
        let path = (await row()?.mediaRelativePath)!, file = library.appendingPathComponent(path), before = try Data(contentsOf: file)
        let removable = try await inbox.removableAudio()
        XCTAssertEqual(removable, [path])
        try FileManager.default.removeItem(at: file)
        try await inbox.makeAudioAgain(of: id, path: path)
        XCTAssertEqual(try Data(contentsOf: file), before)
    }

    func testAnUnknownCodecWaitsForANewerApp() async throws {
        var all = try parts(1)
        all[0].header.sound = .init(codec: "new", packetSamples: 320)
        try await send(all)
        let result = await work.run(now: tomorrow)
        XCTAssertEqual(result.created, [])
        let place = try await place()
        XCTAssertEqual(place, "arriving")
    }

    func testAContinuousRecordingGoesOnAfterAnEnd() async throws {
        var all = try parts(2)
        for place in all.indices { all[place].header.kind = .continuous }
        try await send(all)
        _ = await work.run()
        var more = try [MadeUpSound.part(3, of: id, at: 60), MadeUpSound.part(4, of: id, at: 61, end: .complete)]
        for place in more.indices { more[place].header.kind = .continuous }
        try await send([more[0]])
        var result = await work.run()
        XCTAssertEqual(result.changed, [], "it has no new end yet")
        try await send([more[1]])
        result = await work.run()
        XCTAssertEqual(result.changed, [id])
        let row = await row()
        XCTAssertEqual(seconds(row) ?? 0, 0.3, accuracy: 0.001)
    }

    func testANameThatAPersonGaveBecomesTheTitle() async throws {
        let titles = ["Budget with Asha.m4a": "Budget with Asha", "REC_0012.m4a": nil, "2026-12-28 10_30_00.mp3": nil, "New Recording 7.m4a": nil, "12-28 Site visit notes.mp3": "12-28 Site visit notes"]
        for (name, title) in titles { XCTAssertEqual(FileTitle.title(of: name), title, name) }
        try await send(MadeUpInbox.parts(1, of: id, original: .init(name: "Budget with Asha.m4a", sha256: String(repeating: "a", count: 64))))
        _ = await work.run()
        let row = await row()
        XCTAssertEqual(row?.title, "Budget with Asha")
        XCTAssertEqual(row?.hasGeneratedTitle, false)
    }

    func testThePresentRecordingsFromPlaudShowTheirDevice() {
        let old = LibraryRecording(title: "x", source: .imported, mediaRelativePath: "Plaud/a.mp3")
        XCTAssertEqual(old.deviceName, "Plaud")
        XCTAssertNil(old.device)
        XCTAssertEqual(LibraryRecording(title: "x", source: .imported, mediaRelativePath: "Other/a.mp3").deviceName, "Imported")
        XCTAssertEqual(LibraryRecording(title: "x", source: .pendant(deviceName: "Pendant"), mediaRelativePath: "Plaud/a.mp3").deviceName, "Pendant")
    }

    // MARK: - Rows that are not from the inbox

    /// The iPhone sends the IDs. A wrong one must not change or delete a recording of the Pendant.
    func testARowOfTheSameIDFromElsewhereIsNeverTouched() async throws {
        for source in [RecordingSource.pendant(deviceName: "Pendant"), .imported] {
            let other = LibraryRecording(id: UUID(), title: "Pendant recording", source: source, mediaRelativePath: "Other/a.wav", startedAt: Date(timeIntervalSince1970: 1_800_000_000), processingState: .captured)
            try await store.create(other)
            let before = await store.recording(id: other.id)
            _ = await inbox.store(try MadeUpInbox.parts(2, of: other.id).map(MadeUpInbox.item))
            var result = await work.run(now: tomorrow)
            XCTAssertEqual(result.created + result.changed, [])
            var after = await store.recording(id: other.id)
            XCTAssertEqual(after, before)
            for mark in [RecordingInbox.Mark.textOnly, .deleted] {
                try await inbox.mark(other.id, as: mark)
                result = await work.run()
                after = await store.recording(id: other.id)
                XCTAssertEqual(after, before)
            }
        }
    }

    // MARK: - Deletions on the Mac

    func testADeletionOnTheMacStartsWithTheMark() async throws {
        try await send(parts(2))
        _ = await work.run()
        let pendant = UUID()
        let started = await work.beginDeletion([id, pendant], as: .deleted)
        XCTAssertEqual([started.marked, started.failed], [[id], []], "the inbox does not know the other one")
        var late = await inbox.store(try parts(2).map(MadeUpInbox.item))
        XCTAssertEqual(late.answer.pages[0].problem, "deleted")
        // The row could not be deleted: nothing has changed.
        await work.endDeletion(started, done: [])
        late = await inbox.store(try parts(2).map(MadeUpInbox.item))
        XCTAssertNil(late.answer.pages[0].problem)
        let numbers = try await inbox.numbers(of: id)
        XCTAssertEqual(numbers.count, 3)

        let second = await work.beginDeletion([id], as: .deleted)
        try await store.delete(id: id)
        await work.endDeletion(second, done: [id])
        let place = try await place(), left = try await inbox.numbers(of: id)
        XCTAssertEqual(place, "deleted")
        XCTAssertEqual(left, [])
    }

    func testWithoutAMarkOnTheDiskNothingIsDeleted() async throws {
        try await send(parts(2))
        _ = await work.run()
        let note = library.appendingPathComponent("Inbox/notes/\(id.uuidString).json")
        try Data("{".utf8).write(to: note)
        try open()
        let started = await work.beginDeletion([id], as: .deleted)
        XCTAssertEqual([started.marked, started.failed], [[], [id]])
    }

    /// First only the audio, and later all of it from the iPhone.
    func testATextOnlyRecordingCanBeDeletedFromTheIPhone() async throws {
        try await send(parts(2))
        _ = await work.run()
        try await inbox.mark(id, as: .textOnly)
        _ = await work.run()
        try await inbox.mark(id, as: .deleted)
        _ = await work.run()
        let row = await row()
        XCTAssertNil(row)
    }

    func testAnUndoneMarkOfTextOnlyDoesNotLoseThePlaceOfADeletedAudio() async throws {
        try await send(parts(2))
        _ = await work.run()
        try await inbox.mark(id, as: .textOnly)
        _ = await work.run()
        let started = await work.beginDeletion([id], as: .deleted)
        await work.endDeletion(started, done: []) // the row could not be deleted
        let place = try await place()
        XCTAssertEqual(place, "textOnly", "its audio stays deleted")
    }

    // MARK: - What the review found

    private func partFile(_ number: Int) -> URL { library.appendingPathComponent("Inbox/parts/\(id.uuidString)/\(String(format: "%08d", number)).part") }
    private func audioFiles() -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: library.appendingPathComponent("InboxAudio").path)) ?? []).filter { !$0.hasPrefix(".") } }

    /// The iPhone may still have the only good copy.
    func testAPartThatGoesBadOnTheMacCountsAsMissingAndCanBeRepaired() async throws {
        try await send(parts(4))
        _ = await work.run()
        try Data("bad".utf8).write(to: partFile(1))
        try open()
        var state = try await inbox.states(rows: [id])[0]
        XCTAssertEqual(state.missing, [1])
        XCTAssertFalse(state.isComplete)
        let removable = try await inbox.removableAudio()
        XCTAssertEqual(removable, [], "the sound file has the last copy of that part")
        let row = await row(), path = (row?.mediaRelativePath)!
        do { try await inbox.makeAudioAgain(of: id, path: path); XCTFail("a sound file with a hole and the old times") } catch {}
        XCTAssertEqual(seconds(row) ?? 0, 0.4, accuracy: 0.001)

        try Data("bad".utf8).write(to: partFile(4)) // the end part
        try open()
        state = try await inbox.states(rows: [id])[0]
        XCTAssertEqual(state.missing, [1, 4])
        try await send(parts(4))
        state = try await inbox.states(rows: [id])[0]
        XCTAssertTrue(state.isComplete)
        try await inbox.makeAudioAgain(of: id, path: path)
    }

    func testMoreSoundIsNeverLessSound() async throws {
        let all = try parts(6)
        try await send(Array(all[0..<4]))
        _ = await work.run(now: tomorrow)
        try await store.update(id: id) { $0.notes = "x" }
        try await send(Array(all[4...]))
        _ = await work.run()
        try Data("bad".utf8).write(to: partFile(1))
        try open()
        let before = await row()
        do { _ = try await work.addMoreSound(to: id); XCTFail("part 1 is in the row and cannot be read") } catch {}
        let after = await row()
        XCTAssertEqual(after, before)
    }

    /// The answer to the first request was lost, so the iPhone asks again.
    func testImportAgainForARowThatIsThereChangesNothing() async throws {
        try await send(parts(4))
        _ = await work.run()
        try await work.importAgain(id)
        var place = try await place()
        XCTAssertEqual(place, "library")
        try await inbox.mark(id, as: .deleted)
        _ = await work.run()
        let row = await row()
        XCTAssertNil(row)
        place = try await self.place()
        XCTAssertEqual(place, "deleted")
    }

    func testTheRowIsThereAndTheNoteHasOnlyThePlan() async throws {
        try await send(parts(4))
        let numbers = [0, 1, 2, 3], path = RecordingInbox.path(for: id, numbers: numbers)
        try await inbox.plan(.init(numbers: numbers, path: path), for: id, device: "Plaud", title: "Plaud recording")
        try await store.create(LibraryRecording(id: id, title: "Plaud recording", source: .imported, mediaRelativePath: path, processingState: .captured))
        try open()
        let result = await work.run()
        XCTAssertEqual(result, .init())
        let place = try await place()
        XCTAssertEqual(place, "library")
    }

    func testNoSoundOfADeletedRecordingStays() async throws {
        try await send(parts(4))
        _ = await work.run()
        let path = (await row()?.mediaRelativePath)!
        try await inbox.mark(id, as: .deleted)
        _ = await work.run()
        XCTAssertEqual(audioFiles(), [])
        // A stop of the app left a file that nothing names. A row of another kind keeps its file.
        try FileManager.default.createDirectory(at: library.appendingPathComponent("InboxAudio"), withIntermediateDirectories: true)
        try Data([1]).write(to: library.appendingPathComponent(path))
        let other = UUID(), kept = "InboxAudio/\(other.uuidString)-000000000000.wav"
        try Data([1]).write(to: library.appendingPathComponent(kept))
        try await store.create(LibraryRecording(id: other, title: "x", source: .imported, mediaRelativePath: kept, processingState: .ready))
        try open()
        _ = await work.run()
        XCTAssertEqual(audioFiles(), [String(kept.dropFirst("InboxAudio/".count))])
    }

    /// After a loss of power the row can be back, and its note says only "deleted".
    func testARowThatCameBackAfterItsDeletionGoes() async throws {
        try await send(parts(2))
        _ = await work.run()
        let old = await row()!
        try await inbox.mark(id, as: .deleted)
        _ = await work.run()
        try await store.create(old)
        try open()
        _ = await work.run()
        let row = await row()
        XCTAssertNil(row)
    }

    func testAnUndoDoesNotTakeBackTheDeletionOfTheIPhone() async throws {
        try await send(parts(2))
        _ = await work.run()
        let started = await work.beginDeletion([id], as: .deleted)
        try await inbox.mark(id, as: .deleted, at: Date().addingTimeInterval(1))
        let left = await work.endDeletion(started, done: [])
        XCTAssertEqual(left, [])
        let place = try await place()
        XCTAssertEqual(place, "deleted")
    }

    func testARecordingWithoutAProblemDoesNotWaitForOneWithAProblem() async throws {
        let bad = UUID(), notes = library.appendingPathComponent("Inbox/notes")
        try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
        try Data("{".utf8).write(to: notes.appendingPathComponent("\(bad.uuidString).json"))
        try await send(parts(2))
        let result = await work.run()
        XCTAssertEqual(result.created, [id])
        XCTAssertEqual(result.failed, 1)
    }
}
