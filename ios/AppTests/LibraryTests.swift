import Domain
@testable import PendantKit
import XCTest
@testable import Pendant

@MainActor
final class LibraryTests: XCTestCase {
    private var made: MadeUpPages!
    private let run = UUID().uuidString
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    override func setUp() async throws {
        made = try MadeUpPages()
        FakeMac.headers = [:]
    }
    override func tearDown() async throws { FakeMac.ended(run) } // a last refresh can go on

    private func until(_ what: () -> Bool) async { for _ in 0..<250 where !what() { try? await Task.sleep(for: .milliseconds(20)) } }

    private func recording(_ title: String, at offset: TimeInterval = 0) -> LibraryRecording {
        LibraryRecording(title: title, source: .pendant(deviceName: "Pendant"), startedAt: start.addingTimeInterval(offset), endedAt: start.addingTimeInterval(offset + 60))
    }

    private func store() -> LibraryStore {
        let store = LibraryStore()
        store.makeClient = { [run] in MacClient($0, session: URLSession(configuration: FakeMac.settings(of: run))) }
        store.link = FakeMac.link
        store.open(folder: made.folder)
        return store
    }

    nonisolated private static func data(_ recordings: [LibraryRecording], revision: String) -> Data {
        try! PhoneLink.encoder.encode(LibrarySnapshot(revision: revision, recordings: recordings, importedPages: [:]))
    }

    func testTheLibraryIsSavedAndAnErrorIsNeverAnEmptyLibrary() async throws {
        let one = recording("One"), two = recording("Two", at: 100)
        let status = Locked(200), asked = Locked<[String?]>([])
        FakeMac.answer = { request, _ in
            asked.value.append(request.value(forHTTPHeaderField: "If-None-Match"))
            return (status.value, status.value == 200 ? Self.data([one, two], revision: "\"1\"") : Data())
        }
        let first = store()
        XCTAssertFalse(first.hasLibrary)
        first.refresh()
        await until { first.hasLibrary && !first.isRefreshing }
        XCTAssertEqual(first.recordings.map(\.title), ["Two", "One"])

        let later = store()
        await until { later.hasLibrary }
        for next in [503, 401, 500, 304] {
            status.value = next
            later.refresh()
            await until { !later.isRefreshing }
            XCTAssertEqual(later.recordings.count, 2, "\(next)")
            XCTAssertEqual(later.problem == nil, next == 304)
        }
        XCTAssertEqual(asked.value, [nil, "\"1\"", "\"1\"", "\"1\"", "\"1\""])
    }

    func testAnEditIsShownAtOnceSurvivesANewStartAndLeavesWhenTheLibraryCame() async throws {
        let one = recording("Old")
        let isThere = Locked(true), library = Locked(one), sent = Locked<[PhoneChange]>([]), result = Locked(ChangeResult.applied)
        FakeMac.answer = { request, body in
            guard isThere.value else { return (503, Data()) }
            guard request.url?.path == "/v1/changes" else { return (200, Self.data([library.value], revision: "\(library.value.title)")) }
            let changes = try! PhoneLink.decoder.decode([PhoneChange].self, from: body)
            sent.value += changes
            if result.value == .applied { for change in changes { _ = change.edit.apply(to: &library.value) } }
            return (200, try! PhoneLink.encoder.encode(changes.map { ChangeAnswer(id: $0.id, result: result.value) }))
        }
        let first = store()
        first.refresh()
        await until { first.hasLibrary && !first.isRefreshing }
        isThere.value = false
        XCTAssertNil(first.edit(first.recordings[0], .title(old: "Old", new: "New")))
        XCTAssertEqual(first.recordings[0].title, "New")
        XCTAssertTrue(first.isWaiting(one.id))
        XCTAssertEqual(first.changes?.items.first?.change.seenUpdatedAt, first.recordings[0].updatedAt, "what the person saw")
        await until { !first.isRefreshing }

        let later = store()
        await until { later.hasLibrary }
        XCTAssertEqual(later.recordings[0].title, "New")
        isThere.value = true
        result.value = .failed
        later.refresh()
        await until { !later.isRefreshing }
        XCTAssertEqual(later.recordings[0].title, "New", "a change that failed is tried again")
        XCTAssertEqual(later.waitingChanges, 1)
        result.value = .applied
        later.refresh()
        await until { !later.isRefreshing }
        XCTAssertEqual(later.recordings[0].title, "New")
        XCTAssertEqual(later.changes?.items, [])
        XCTAssertEqual(Set(sent.value.map(\.id)).count, 1, "the same change keeps its ID")
    }

    /// Through iCloud, both can come at the same time, and the one that came by itself is gone there.
    func testAnOlderAnswerDoesNotReplaceALibraryThatCameByItself() async throws {
        let isHeld = Locked(true), asked = Locked(0)
        FakeMac.answer = { request, _ in
            guard request.url?.path == "/v1/library" else { return (404, Data()) }
            asked.value += 1
            guard asked.value == 1 else { return (304, Data()) }
            while isHeld.value { Thread.sleep(forTimeInterval: 0.005) }
            return (200, Self.data([], revision: "old"))
        }
        let store = store()
        store.refresh()
        await until { asked.value == 1 }
        await store.libraryCame(Self.data([recording("New")], revision: "new"), madeAt: .now.addingTimeInterval(1))
        XCTAssertEqual(store.recordings.map(\.title), ["New"])
        isHeld.value = false
        await until { !store.isRefreshing }
        XCTAssertEqual(store.recordings.map(\.title), ["New"])
        XCTAssertEqual(asked.value, 2, "it asks again")
        let file = made.folder.appendingPathComponent(LibraryStore.libraryFile)
        XCTAssertEqual(try PhoneLink.decoder.decode(LibrarySnapshot.self, from: Data(contentsOf: file)).revision, "new")
    }

    func testThePrivateSwitch() async throws {
        var one = recording("One")
        one.tags = ["Work"]
        let isThere = Locked(true), library = Locked(one), sent = Locked<[PhoneEdit]>([])
        FakeMac.answer = { request, body in
            guard isThere.value else { return (503, Data()) }
            guard request.url?.path == "/v1/changes" else { return (200, Self.data([library.value], revision: library.value.tags.joined())) }
            let changes = try! PhoneLink.decoder.decode([PhoneChange].self, from: body)
            sent.value += changes.map(\.edit)
            for change in changes { _ = change.edit.apply(to: &library.value) }
            return (200, try! PhoneLink.encoder.encode(changes.map { ChangeAnswer(id: $0.id, result: .applied) }))
        }
        let store = store()
        store.refresh()
        await until { store.hasLibrary && !store.isRefreshing }
        isThere.value = false
        XCTAssertNil(store.edit(store.recordings[0], .privateMark(true, on: store.recordings[0])))
        XCTAssertTrue(store.recordings[0].isPrivate)
        XCTAssertEqual(store.recordings[0].visibleTags, ["Work"])
        XCTAssertTrue(store.isPrivateMarkWaiting(one.id), "other apps can still get it")
        XCTAssertFalse(store.mayShare(one.id))
        await until { !store.isRefreshing }
        isThere.value = true
        store.refresh()
        await until { !store.isRefreshing }
        XCTAssertTrue(library.value.isPrivate)
        XCTAssertFalse(store.isPrivateMarkWaiting(one.id))
        XCTAssertFalse(store.mayShare(one.id))
        XCTAssertNil(store.edit(store.recordings[0], .title(old: "One", new: "Two")))
        XCTAssertFalse(store.isPrivateMarkWaiting(one.id), "this is another change")
        await until { !store.isRefreshing }
        XCTAssertNil(store.edit(store.recordings[0], .privateMark(false, on: store.recordings[0])))
        XCTAssertFalse(store.mayShare(one.id), "Wait for the Mac to confirm the removal too")
        store.refresh()
        await until { !store.isRefreshing && !store.isWaiting(one.id) }
        XCTAssertEqual(library.value.tags, ["Work"])
        XCTAssertTrue(store.mayShare(one.id))
        XCTAssertEqual(sent.value.first, .tags(added: ["Private"], removed: []), "a message that every version of the Mac app knows")
    }

    func testAnEditThatTheMacDoesNotTakeStopsNeitherTheLibraryNorTheOthers() async throws {
        let bad = recording("Bad"), good = recording("Good", at: 100)
        for (status, isLasting) in [(400, true), (503, false)] {
            let isThere = Locked(false), isWell = Locked(false), revision = Locked(0)
            let badID = bad.id
            FakeMac.answer = { request, body in
                guard isThere.value else { return (503, Data()) }
                guard request.url?.path == "/v1/changes" else { revision.value += 1; return (200, Self.data([bad, good], revision: "\(revision.value)")) }
                let changes = try! PhoneLink.decoder.decode([PhoneChange].self, from: body)
                if !isWell.value, changes.contains(where: { @Sendable in $0.recordingID == badID }) { return (status, Data()) }
                return (200, try! PhoneLink.encoder.encode(changes.map { @Sendable in ChangeAnswer(id: $0.id, result: .applied) }))
            }
            try? FileManager.default.removeItem(at: made.file(LibraryStore.changesFile))
            let store = store()
            XCTAssertNil(store.edit(bad, .title(old: "Bad", new: "X")))
            XCTAssertNil(store.edit(good, .title(old: "Good", new: "Y")))
            await until { !store.isRefreshing }
            XCTAssertEqual(store.waitingChanges, 2, "the Mac was not there")
            isThere.value = true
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
                isWell.value = true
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

    private func sound(_ id: UUID = UUID(), at offset: TimeInterval, _ words: String? = nil) -> LibraryDays.Sound {
        let from = start.addingTimeInterval(offset)
        let line = words.map { QuickText.Line(id: UUID(), start: from, end: from.addingTimeInterval(2), text: $0) }
        return LibraryDays.Sound(recording: SoundRecording(id: id, start: from, end: from.addingTimeInterval(51), audio: 51, isClosed: true, damaged: 0), device: "Glasses", lines: line.map { [$0] } ?? [])
    }

    func testRecordingsOfAllDevicesAreInOneListByTime() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let one = recording("Budget"), two = recording("Walk", at: 86_400), note = sound(at: 86_450, "Call the café"), old = sound(at: 60)
        let local = LocalRecording(id: "x", start: start.addingTimeInterval(86_500), end: start.addingTimeInterval(86_600), pages: [], audio: 60)
        func days(_ search: String) -> [[String]] { LibraryDays.days([one, two], [local], [old, note], search: search, calendar: calendar).map { $0.rows.map(\.id) } }
        XCTAssertEqual(days(""), [["x", note.recording.id.uuidString, two.id.uuidString], [old.recording.id.uuidString, one.id.uuidString]])
        XCTAssertEqual(days("cafe"), [[note.recording.id.uuidString]])
        XCTAssertEqual(days("personal note").flatMap { $0 }, [note.recording.id.uuidString, old.recording.id.uuidString])
    }

    func testARecordingThatTheMacHasGivesOneRow() {
        let id = UUID(), ofTheMac = LibraryRecording(id: id, title: "A plan", source: .imported, startedAt: start)
        let rows = LibraryDays.days([ofTheMac], [], [sound(id, at: 0, "draft words")], search: "").flatMap(\.rows)
        XCTAssertEqual(rows.map(\.title), ["A plan"])
        XCTAssertEqual(LibraryDays.days([ofTheMac], [], [sound(id, at: 0, "draft words")], search: "").flatMap(\.rows).map(\.id), [id.uuidString])
    }

    /// The person deleted it here, and the Mac did not answer yet. The sound is still on this iPhone.
    func testARowThatWasJustDeletedDoesNotComeBackAsTheOneOfTheIPhone() async throws {
        let one = recording("One")
        let isThere = Locked(true)
        FakeMac.answer = { _, _ in isThere.value ? (200, Self.data([one], revision: "\"1\"")) : (503, Data()) }
        let store = store()
        store.refresh()
        await until { store.hasLibrary && !store.isRefreshing }
        isThere.value = false
        XCTAssertNil(store.delete(one))
        XCTAssertEqual(store.recordings, [])
        XCTAssertEqual(store.idsOfTheMac, [one.id])
        let note = sound(one.id, at: 0)
        XCTAssertEqual(LibraryDays.days([], [], [note], hidden: store.idsOfTheMac, search: "").count, 0)
        XCTAssertEqual(LibraryDays.days([], [], [note], search: "").count, 1)
        await until { !store.isRefreshing }
    }

    /// By the ID, and never by the clock: a recording of the Pendant can have the same time.
    func testTheDraftStaysUntilTheMacHasText() {
        let note = sound(at: 0, "draft words")
        var ofTheMac = LibraryRecording(id: note.recording.id, title: "Glasses recording", source: .imported, startedAt: start, device: "Glasses")
        func found(_ all: [LibraryRecording]) -> [String] { LibraryDays.days(all, [], [note], search: "draft words").flatMap(\.rows).map(\.id) }
        XCTAssertEqual(found([ofTheMac, recording("Of the Pendant")]), [note.recording.id.uuidString])
        XCTAssertEqual(LibraryDays.Row.recording(ofTheMac).device, "Glasses")
        ofTheMac.transcriptSegments = [TranscriptSegment(startTime: 0, endTime: 1, text: "Final")]
        XCTAssertEqual(found([ofTheMac]), [])
        ofTheMac.transcriptSegments = []
        ofTheMac.processingState = .ready
        XCTAssertEqual(found([ofTheMac]), [], "the Mac found no speech")
    }

    /// The Mac needs some seconds to delete it, and its library can come before that.
    func testARecordingThatWasDeletedHereDoesNotShowWhileTheMacStillHasIt() {
        let id = UUID(), ofTheMac = LibraryRecording(id: id, title: "A plan", source: .imported, startedAt: start)
        XCTAssertEqual(LibraryDays.days([ofTheMac], [], hidden: [id], deleted: [id], search: "").count, 0)
        XCTAssertEqual(LibraryDays.days([ofTheMac], [], hidden: [id], deleted: [UUID()], search: "").count, 1)
    }

    func testTheSearchFindsWhatEachRowShows() {
        let local = LocalRecording(id: "x", start: start, end: start.addingTimeInterval(60), pages: [], audio: 60)
        func found(_ text: String) -> [String] { LibraryDays.days([recording("Budget", at: 10)], [local], [sound(at: 20)], search: text).flatMap(\.rows).map(\.title) }
        XCTAssertEqual(found("glasses"), ["Personal note"])
        XCTAssertEqual(found("pendant"), ["Budget", "New recording"])
        XCTAssertEqual(found("new rec"), ["New recording"])
        XCTAssertEqual(found("pendant budget"), ["Budget"])
    }

    func testEachRowNamesItsDevice() {
        let local = LocalRecording(id: "x", start: start, end: start.addingTimeInterval(60), pages: [], audio: 60)
        let rows: [LibraryDays.Row] = [.recording(LibraryRecording(title: "", source: .macApplication(name: "Zoom"))), .local(local), .sound(sound(at: 0))]
        XCTAssertEqual(rows.map(\.device), ["Mac", "Pendant", "Glasses"])
        XCTAssertEqual(rows.map(\.title), ["No title", "New recording", "Personal note"])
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
