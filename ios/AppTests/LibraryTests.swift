import Domain
import PendantKit
import XCTest
@testable import Pendant

@MainActor
final class LibraryTests: XCTestCase {
    private var made: MadeUpPages!
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    override func setUp() async throws {
        made = try MadeUpPages()
        FakeMac.headers = [:]
    }

    private func until(_ what: () -> Bool) async { for _ in 0..<250 where !what() { try? await Task.sleep(for: .milliseconds(20)) } }

    private func recording(_ title: String, at offset: TimeInterval = 0) -> LibraryRecording {
        LibraryRecording(title: title, source: .pendant(deviceName: "Pendant"), startedAt: start.addingTimeInterval(offset), endedAt: start.addingTimeInterval(offset + 60))
    }

    private func store() -> LibraryStore {
        let store = LibraryStore()
        store.makeClient = { MacClient($0, session: URLSession(configuration: FakeMac.settings)) }
        store.link = FakeMac.link
        store.open(folder: made.folder)
        return store
    }

    nonisolated private static func data(_ recordings: [LibraryRecording], revision: String) -> Data {
        try! PhoneLink.encoder.encode(LibrarySnapshot(revision: revision, recordings: recordings, importedPages: [:]))
    }

    func testTheLibraryIsSavedAndAnErrorIsNeverAnEmptyLibrary() async throws {
        let one = recording("One"), two = recording("Two", at: 100)
        nonisolated(unsafe) var status = 200, asked: [String?] = []
        FakeMac.answer = { request, _ in
            asked.append(request.value(forHTTPHeaderField: "If-None-Match"))
            return (status, status == 200 ? Self.data([one, two], revision: "\"1\"") : Data())
        }
        let first = store()
        XCTAssertFalse(first.hasLibrary)
        first.refresh()
        await until { first.hasLibrary && !first.isRefreshing }
        XCTAssertEqual(first.recordings.map(\.title), ["Two", "One"])

        let later = store()
        await until { later.hasLibrary }
        for next in [503, 401, 500, 304] {
            status = next
            later.refresh()
            await until { !later.isRefreshing }
            XCTAssertEqual(later.recordings.count, 2, "\(next)")
            XCTAssertEqual(later.problem == nil, next == 304)
        }
        XCTAssertEqual(asked, [nil, "\"1\"", "\"1\"", "\"1\"", "\"1\""])
    }

    func testAnEditIsShownAtOnceSurvivesANewStartAndLeavesWhenTheLibraryCame() async throws {
        let one = recording("Old")
        nonisolated(unsafe) var isThere = true, library = one, sent: [PhoneChange] = [], result = ChangeResult.applied
        FakeMac.answer = { request, body in
            guard isThere else { return (503, Data()) }
            guard request.url?.path == "/v1/changes" else { return (200, Self.data([library], revision: "\(library.title)")) }
            let changes = try! PhoneLink.decoder.decode([PhoneChange].self, from: body)
            sent += changes
            if result == .applied { for change in changes { _ = change.edit.apply(to: &library) } }
            return (200, try! PhoneLink.encoder.encode(changes.map { ChangeAnswer(id: $0.id, result: result) }))
        }
        let first = store()
        first.refresh()
        await until { first.hasLibrary && !first.isRefreshing }
        isThere = false
        XCTAssertNil(first.edit(first.recordings[0], .title(old: "Old", new: "New")))
        XCTAssertEqual(first.recordings[0].title, "New")
        XCTAssertTrue(first.isWaiting(one.id))
        XCTAssertEqual(first.changes?.items.first?.change.seenUpdatedAt, first.recordings[0].updatedAt, "what the person saw")
        await until { !first.isRefreshing }

        let later = store()
        await until { later.hasLibrary }
        XCTAssertEqual(later.recordings[0].title, "New")
        isThere = true
        result = .failed
        later.refresh()
        await until { !later.isRefreshing }
        XCTAssertEqual(later.recordings[0].title, "New", "a change that failed is tried again")
        XCTAssertEqual(later.waitingChanges, 1)
        result = .applied
        later.refresh()
        await until { !later.isRefreshing }
        XCTAssertEqual(later.recordings[0].title, "New")
        XCTAssertEqual(later.changes?.items, [])
        XCTAssertEqual(Set(sent.map(\.id)).count, 1, "the same change keeps its ID")
    }

    func testThePrivateSwitch() async throws {
        var one = recording("One")
        one.tags = ["Work"]
        nonisolated(unsafe) var isThere = true, library = one, sent: [PhoneEdit] = []
        FakeMac.answer = { request, body in
            guard isThere else { return (503, Data()) }
            guard request.url?.path == "/v1/changes" else { return (200, Self.data([library], revision: library.tags.joined())) }
            let changes = try! PhoneLink.decoder.decode([PhoneChange].self, from: body)
            sent += changes.map(\.edit)
            for change in changes { _ = change.edit.apply(to: &library) }
            return (200, try! PhoneLink.encoder.encode(changes.map { ChangeAnswer(id: $0.id, result: .applied) }))
        }
        let store = store()
        store.refresh()
        await until { store.hasLibrary && !store.isRefreshing }
        isThere = false
        XCTAssertNil(store.edit(store.recordings[0], .privateMark(true, on: store.recordings[0])))
        XCTAssertTrue(store.recordings[0].isPrivate)
        XCTAssertEqual(store.recordings[0].visibleTags, ["Work"])
        XCTAssertTrue(store.isPrivateMarkWaiting(one.id), "other apps can still get it")
        await until { !store.isRefreshing }
        isThere = true
        store.refresh()
        await until { !store.isRefreshing }
        XCTAssertTrue(library.isPrivate)
        XCTAssertFalse(store.isPrivateMarkWaiting(one.id))
        XCTAssertNil(store.edit(store.recordings[0], .title(old: "One", new: "Two")))
        XCTAssertFalse(store.isPrivateMarkWaiting(one.id), "this is another change")
        await until { !store.isRefreshing }
        XCTAssertNil(store.edit(store.recordings[0], .privateMark(false, on: store.recordings[0])))
        store.refresh()
        await until { !store.isRefreshing && !store.isWaiting(one.id) }
        XCTAssertEqual(library.tags, ["Work"])
        XCTAssertEqual(sent.first, .tags(added: ["Private"], removed: []), "a message that every version of the Mac app knows")
    }

    func testAnEditThatTheMacDoesNotTakeStopsNeitherTheLibraryNorTheOthers() async throws {
        let bad = recording("Bad"), good = recording("Good", at: 100)
        for (status, isLasting) in [(400, true), (503, false)] {
            nonisolated(unsafe) var isThere = false, isWell = false, revision = 0
            let badID = bad.id
            FakeMac.answer = { request, body in
                guard isThere else { return (503, Data()) }
                guard request.url?.path == "/v1/changes" else { revision += 1; return (200, Self.data([bad, good], revision: "\(revision)")) }
                let changes = try! PhoneLink.decoder.decode([PhoneChange].self, from: body)
                if !isWell, changes.contains(where: { @Sendable in $0.recordingID == badID }) { return (status, Data()) }
                return (200, try! PhoneLink.encoder.encode(changes.map { @Sendable in ChangeAnswer(id: $0.id, result: .applied) }))
            }
            try? FileManager.default.removeItem(at: made.file(LibraryStore.changesFile))
            let store = store()
            XCTAssertNil(store.edit(bad, .title(old: "Bad", new: "X")))
            XCTAssertNil(store.edit(good, .title(old: "Good", new: "Y")))
            await until { !store.isRefreshing }
            XCTAssertEqual(store.waitingChanges, 2, "the Mac was not there")
            isThere = true
            store.refresh()
            await until { !store.isRefreshing }
            XCTAssertTrue(store.hasLibrary, "\(status)")
            XCTAssertNil(store.problem)
            XCTAssertEqual(store.needThePerson.map(\.change.recordingID), [bad.id])
            XCTAssertEqual(store.changes?.items.count, 1)
            XCTAssertEqual(store.waitingChanges, isLasting ? 0 : 1)
            if isLasting {
                XCTAssertEqual(store.recording(bad.id)?.title, "Bad")
                store.drop(store.needThePerson[0])
            } else {
                XCTAssertEqual(store.recording(bad.id)?.title, "X")
                isWell = true
                store.refresh()
                await until { !store.isRefreshing }
            }
            XCTAssertEqual(store.changes?.items, [])
        }
    }

    func testTypedNotesSurviveTheEndOfTheAppAndTheEndOfTheRecording() throws {
        var one = recording("One")
        one.notes = "a"
        let first = store()
        first.type("ab", in: one)
        first.type("abc", in: one)
        XCTAssertEqual(first.changes?.items, [])
        let later = store()
        XCTAssertEqual(later.changes?.items.map(\.change.edit), [.notes(old: "a", new: "abc")])
        XCTAssertEqual(later.changes?.items.map(\.title), ["One"])
        XCTAssertEqual(later.drafts, [:])
        XCTAssertEqual(store().changes?.items.count, 1, "only one time")
        later.type("a", in: one)
        XCTAssertNil(later.saveDraft(one.id))
        XCTAssertEqual(later.changes?.items.count, 1, "nothing was changed")
        later.type("abcd", in: one)
        later.leave()
        XCTAssertEqual(later.changes?.items.count, 2)
    }

    func testOnlyTheSoundThatPlaysStaysOnTheDisk() throws {
        try fill(0..<30, from: 0)
        let pages = made.ledger.records.map(\.identity).sorted { $0.pageIndex < $1.pageIndex }, folder = made.file("sound")
        let first = try LocalRecordings.export(Array(pages[0..<10]), from: made.ledger, to: folder)
        let second = try LocalRecordings.export(Array(pages[10..<20]), from: made.ledger, to: folder, playing: first)
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path) && FileManager.default.fileExists(atPath: second.path))
        let third = try LocalRecordings.export(Array(pages[20..<30]), from: made.ledger, to: folder, playing: second)
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path) && FileManager.default.fileExists(atPath: third.path))
        XCTAssertThrowsError(try LocalRecordings.export(pages, from: made.ledger, to: folder, free: LocalRecordings.spaceForPages))
        LocalRecordings.clean(folder)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
    }

    func testEditsOfOneRecordingGoOneAfterTheOther() throws {
        var queue = try ChangeQueue(file: made.file("changes"))
        let a = UUID(), b = UUID()
        let changes = [PhoneChange(recordingID: a, edit: .title(old: "1", new: "2")), PhoneChange(recordingID: a, edit: .title(old: "2", new: "3")), PhoneChange(recordingID: b, edit: .notes(old: "", new: "n"))]
        for change in changes { try queue.add(change, title: "") }
        XCTAssertEqual(queue.next().map(\.id), [changes[0].id, changes[2].id])
        try queue.take([ChangeAnswer(id: changes[0].id, result: .applied)])
        XCTAssertEqual(queue.next().map(\.id), [changes[1].id, changes[2].id])
    }

    func testADeleteHidesTheRecordingAndComesBackWhenTheMacAsks() throws {
        let one = recording("One")
        var queue = try ChangeQueue(file: made.file("changes"))
        let change = PhoneChange(recordingID: one.id, edit: .delete(seenUpdatedAt: one.updatedAt, seenEndedAt: one.endedAt))
        try queue.add(change, title: one.title)
        XCTAssertNil(queue.shown(one))
        try queue.take([ChangeAnswer(id: change.id, result: .needsDecision)])
        XCTAssertNotNil(queue.shown(one))
        XCTAssertTrue(try ChangeQueue(file: made.file("changes")).items[0].needsThePerson)
        let again = PhoneChange(recordingID: one.id, edit: change.edit)
        try queue.replace(change.id, with: again, title: one.title)
        XCTAssertEqual(queue.next().map(\.id), [again.id])
    }

    func testAChangeFromBeforeTheNewFieldStaysValid() throws {
        let old = #"{"id":"00000000-0000-0000-0000-00000000000A","recordingID":"00000000-0000-0000-0000-00000000000B","madeAt":1800000000,"edit":{"title":{"old":"a","new":"b"}}}"#
        XCTAssertNil(try PhoneLink.decoder.decode(PhoneChange.self, from: Data(old.utf8)).seenUpdatedAt)
    }

    func testNoEditDisappearsWithoutAMessage() throws {
        let one = recording("One"), file = made.file("changes")
        for result in [ChangeResult.merged, .notFound, .needsDecision, .failed] {
            try? FileManager.default.removeItem(at: file)
            var queue = try ChangeQueue(file: file)
            let change = PhoneChange(recordingID: one.id, edit: .notes(old: "", new: "mine"))
            try queue.add(change, title: one.title)
            try queue.take([ChangeAnswer(id: change.id, result: result)])
            try queue.libraryCame(after: queue.doneIDs)
            let later = try ChangeQueue(file: file)
            XCTAssertTrue(!later.messages.isEmpty || later.items.contains { $0.needsThePerson || $0.state == .waiting }, "\(result)")
        }
    }

    func testAListOfEditsThatCannotBeReadIsAnError() throws {
        try Data("{".utf8).write(to: made.file("changes"))
        XCTAssertThrowsError(try ChangeQueue(file: made.file("changes")))
        try Data("{".utf8).write(to: made.file(LibraryStore.changesFile))
        let store = store()
        XCTAssertNotNil(store.fileProblem)
        XCTAssertNotNil(store.edit(recording("One"), .title(old: "One", new: "Two")))
    }

    func testEachKindOfEdit() throws {
        var one = recording("One")
        let task = ActionItem(text: "Call"), done = ActionItem(id: task.id, text: "Call", state: .completed)
        one.tags = ["a", "b"]
        for edit in [PhoneEdit.task(old: nil, new: task), .task(old: task, new: done), .tags(added: ["c", "a"], removed: ["b"]), .speakerName(label: "Speaker 1", old: nil, new: "Kim")] {
            XCTAssertTrue(edit.apply(to: &one))
        }
        XCTAssertEqual(one.actionItems, [done])
        XCTAssertEqual(one.tags, ["a", "c"])
        XCTAssertEqual(one.speakerName("Speaker 1"), "Kim")
        XCTAssertTrue(PhoneEdit.task(old: done, new: nil).apply(to: &one))
        XCTAssertTrue(PhoneEdit.speakerName(label: "Speaker 1", old: "Kim", new: " ").apply(to: &one))
        XCTAssertEqual(one.actionItems, [])
        XCTAssertEqual(one.speakerName("Speaker 1"), "Speaker 1")
    }

    func testTheListByDayAndTheSearch() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        var one = recording("Budget"), two = recording("Walk", at: 86_400)
        one.transcriptSegments = [TranscriptSegment(startTime: 0, endTime: 1, text: "The café opens")]
        two.notes = "buy shoes"
        let local = LocalRecording(id: "x", start: start.addingTimeInterval(86_500), end: start.addingTimeInterval(86_600), pages: [], audio: 60)
        let days = LibraryDays.days([one, two], [local], search: "", calendar: calendar)
        XCTAssertEqual(days.map { $0.rows.map(\.id) }, [["x", two.id.uuidString], [one.id.uuidString]])
        func found(_ text: String) -> [String] { LibraryDays.days([one, two], [local], search: text, calendar: calendar).flatMap(\.rows).map(\.id) }
        XCTAssertEqual(found("CAFE budget"), [one.id.uuidString])
        XCTAssertEqual(found("shoes"), [two.id.uuidString])
        XCTAssertEqual(found("shoes budget"), [])
    }

    // MARK: Recordings that the Mac does not have yet

    private func fill(_ indexes: Range<Int>, from offset: TimeInterval) throws {
        for (place, index) in indexes.enumerated() { _ = try made.page(index, data: MadeUpPage.data(at: start.addingTimeInterval(offset + Double(place) * 1.5)), at: 0) }
    }

    func testPagesThatTheMacHasNotImportedGiveRecordings() async throws {
        try fill(0..<40, from: 0)
        try fill(40..<60, from: 60 + 121)
        let finder = LocalRecordings()
        let all = await finder.find(in: made.ledger, imported: [:])
        XCTAssertEqual(all.map(\.pages.count), [40, 20])
        XCTAssertEqual(all[0].start, start)
        XCTAssertEqual(all[0].end.timeIntervalSince(start), 60, accuracy: 0.1)
        XCTAssertEqual(all[0].audio, 60, accuracy: 0.1)
        let rest = await finder.find(in: made.ledger, imported: ["1/2": 39])
        XCTAssertEqual(rest.map(\.pages.count), [20])
        let none = await finder.find(in: made.ledger, imported: ["1/2": 59])
        XCTAssertEqual(none, [])
    }

    func testOwnPagesGiveSound() throws {
        try fill(0..<40, from: 0)
        try fill(40..<60, from: 181)
        var one = recording("One")
        one.pendantEncounterKey = made.ledger.records.first { $0.identity.pageIndex == 0 }?.identity.stableKey
        let pages = try XCTUnwrap(OwnPages.of(one, in: made.ledger))
        XCTAssertEqual(pages.map(\.pageIndex), Array(0..<40))
        let file = try LocalRecordings.export(pages, from: made.ledger, to: made.file("sound"))
        XCTAssertEqual(try AVAudioPlayerLength.of(file), 60, accuracy: 0.1)
    }

    func testOwnPagesAreNotUsedWhenOneIsMissing() throws {
        try fill(0..<10, from: 0)
        try fill(11..<40, from: 16.5)
        try fill(40..<60, from: 181)
        var one = recording("One")
        one.pendantEncounterKey = made.ledger.records.first { $0.identity.pageIndex == 0 }?.identity.stableKey
        XCTAssertNil(OwnPages.of(one, in: made.ledger))
        one.pendantEncounterKey = "unknown"
        XCTAssertNil(OwnPages.of(one, in: made.ledger))
    }

    func testTheSoundOfTheMacIsKeptFor30DaysAndUntilTheRecordingGrows() throws {
        let cache = AudioCache(folder: made.file("audio"))
        var one = recording("One")
        XCTAssertNil(cache.saved(one))
        try Data("sound".utf8).write(to: made.file("temporary"))
        _ = try cache.keep(made.file("temporary"), for: one)
        XCTAssertNotNil(cache.saved(one, at: start))
        cache.clean(at: start.addingTimeInterval(29 * 86_400))
        XCTAssertNotNil(cache.saved(one, at: start))
        one.endedAt = one.endedAt?.addingTimeInterval(60)
        XCTAssertNil(cache.saved(one))
        cache.clean(at: start.addingTimeInterval(31 * 86_400))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: made.file("audio").path), [])
    }
}
