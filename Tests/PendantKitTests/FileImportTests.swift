import AVFoundation
import Domain
import Foundation
import XCTest
@testable import PendantKit

final class FileImportTests: XCTestCase {
    private var root = URL(fileURLWithPath: "/")
    private let start = Date(timeIntervalSince1970: 1_798_000_000)
    private var library: URL { root.appendingPathComponent("library") }
    private var shelf: ImportShelf { ImportShelf(folder: root.appendingPathComponent("shelf")) }

    override func setUpWithError() throws { root = try PageFixtures.makeRoot("FileImport") }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func file(_ name: String = "a.wav", seconds: Double = 1, hertz: Float = 440, m4a: Bool = false) async throws -> (url: URL, plan: ImportPlan) {
        let url = root.appendingPathComponent(name)
        try MadeUpFile.write(url, seconds: seconds, m4a: m4a, hertz: hertz)
        return (url, ImportPlan(file: try await SoundFile.look(at: url), start: start, timeFrom: .person, device: "Plaud"))
    }

    // MARK: Into parts

    func testAFileBecomesParts() async throws {
        for (name, m4a) in [("a.wav", false), ("b.m4a", true)] {
            let (url, plan) = try await file(name, seconds: 12, m4a: m4a)
            let all = try plan.parts(of: url), id = RecordingID.make(device: "file", item: plan.sha256)
            XCTAssertEqual(all.map(\.header.number), [0, 1, 2, 3])
            XCTAssertEqual(Double(all.map(\.header.samples).reduce(0, +)), 192_000, accuracy: 2_100, name)
            XCTAssertEqual(all[1].header.start.wall.timeIntervalSince(start), 5, accuracy: 0.01)
            XCTAssertNil(all[0].header.start.uptime)
            XCTAssertEqual(all.map(\.header.end), [nil, nil, nil, .complete])
            for header in all.map(\.header) {
                XCTAssertEqual(header.recording, id)
                XCTAssertEqual(header.deviceName, "Plaud")
                XCTAssertEqual(header.original, .init(name: name, sha256: plan.sha256))
                XCTAssertEqual(header.timeFrom, .person)
            }
            let heard = all[1].samples(try LiveOpusStream())
            XCTAssertEqual(heard.map { $0 * $0 }.reduce(0, +) / Float(heard.count), 0.045, accuracy: 0.01, "a sine of 0.3")
        }
    }

    func testAFileThatChangedOrIsTooLongIsRefused() async throws {
        var (url, plan) = try await file()
        try MadeUpFile.write(url, seconds: 1, hertz: 900)
        XCTAssertThrowsError(try plan.parts(of: url)) { XCTAssertEqual($0 as? SoundFile.Problem, .changed) }
        plan.seconds = 37 * 3_600
        XCTAssertThrowsError(try plan.parts(of: url)) { XCTAssertEqual($0 as? SoundFile.Problem, .tooLong) }
    }

    // MARK: On the Mac

    func testAFileGoesThroughTheInboxIntoTheLibraryOneTime() async throws {
        let store = try LocalLibraryStore(rootURL: library), inbox = RecordingInbox(libraryFolder: library)
        let work = InboxImport(inbox: inbox, store: store, log: PhoneChangeLog(store: store, libraryFolder: library))
        let (url, plan) = try await file(seconds: 7)
        var state = try await inbox.state(of: plan.id, rows: [])
        XCTAssertNil(state)
        try await inbox.add(url, plan: plan)
        let result = await work.run()
        XCTAssertEqual(result.created, [plan.id])
        let row = await store.recording(id: plan.id)
        XCTAssertEqual(row?.deviceName, "Plaud")
        XCTAssertEqual(row?.startedAt, start)
        XCTAssertEqual(row?.duration ?? 0, 7, accuracy: 0.1)
        let back = root.appendingPathComponent("back.wav")
        try await inbox.copyOriginal(plan.sha256, of: plan.id, to: back)
        XCTAssertEqual(try Data(contentsOf: back), try Data(contentsOf: url))

        // The same file with another name and another time, also when the iPhone sent it: the first one stays.
        let copy = root.appendingPathComponent("other.wav")
        try FileManager.default.copyItem(at: url, to: copy)
        var second = ImportPlan(file: try await SoundFile.look(at: copy), start: start.addingTimeInterval(60), timeFrom: .file, device: "Imported")
        XCTAssertEqual(second.id, plan.id)
        try await inbox.add(copy, plan: second)
        let again = await work.run(), after = await store.recording(id: plan.id)
        XCTAssertEqual(again, .init())
        XCTAssertEqual(after, row)
        state = try await inbox.state(of: plan.id, rows: [plan.id])
        XCTAssertEqual(state?.place, "library")
        XCTAssertEqual(state?.isComplete, true)

        // Deleted: it comes back only when the person says so.
        try await inbox.mark(plan.id, as: .deleted)
        _ = await work.run()
        second.device = "Plaud"
        do { try await inbox.add(copy, plan: second); XCTFail("deleted") } catch RecordingInbox.Problem.isDeleted {}
        try await inbox.removeMark(plan.id)
        try await inbox.add(copy, plan: second)
        let third = await work.run()
        XCTAssertEqual(third.created, [plan.id])
    }

    func testAFileThatWasCutOffKeepsItsFirstTime() async throws {
        let (url, plan) = try await file(seconds: 7), inbox = RecordingInbox(libraryFolder: library)
        _ = await inbox.store([try MadeUpInbox.item(plan.parts(of: url)[0])])
        var second = plan
        second.start = start.addingTimeInterval(3_600)
        try await inbox.add(url, plan: second)
        let headers = try await inbox.contents(of: plan.id).headers
        XCTAssertEqual(headers.map { $0.start.wall.timeIntervalSince(start).rounded() }, [0, 5, 7])
    }

    func testAFullDiskIsAnError() async throws {
        struct Full: Error {}
        let (url, plan) = try await file()
        let inbox = RecordingInbox(libraryFolder: library, disk: DiskFlush(handOver: { _ in }, writeOut: { _ in throw Full() }))
        do { try await inbox.add(url, plan: plan); XCTFail("nothing is on the disk") } catch RecordingInbox.Problem.notStored {}
    }

    // MARK: On the iPhone

    func testTheShelfKeepsPartsAndOriginalUntilTheMacHasAll() async throws {
        let (url, plan) = try await file(seconds: 7), shelf = shelf, inbox = RecordingInbox(libraryFolder: library)
        try shelf.add(url, plan: plan)
        try shelf.add(url, plan: plan)
        XCTAssertEqual(shelf.plans(), [plan])
        XCTAssertEqual(shelf.parts.recordings().map(\.isClosed), [true])
        while let bundle = try await shelf.outbox.next() { try await shelf.outbox.apply(inbox.store(bundle.data).answer) }
        let store = try LocalLibraryStore(rootURL: library)
        var state = try await inbox.states(rows: [])
        XCTAssertEqual(state.map(\.isComplete), [true])
        var removed = try await shelf.removeCopies(state, shown: [plan.id])
        XCTAssertEqual(removed, [], "it is not in the library yet")
        _ = await InboxImport(inbox: inbox, store: store, log: PhoneChangeLog(store: store, libraryFolder: library)).run()
        state = try await inbox.states(rows: [plan.id])
        removed = try await shelf.removeCopies(state, shown: [])
        XCTAssertEqual(removed, [], "the iPhone does not show the row of the Mac yet")
        removed = try await shelf.removeCopies(state, shown: [plan.id])
        XCTAssertEqual(removed, [plan.id])
        XCTAssertEqual(shelf.plans(), [])
        XCTAssertEqual(shelf.parts.recordings(), [])
        let next = try await shelf.outbox.next()
        XCTAssertNil(next)
    }

    /// The app stopped in the middle. iOS has removed the file that it gave to the app.
    func testAnImportGoesOnAfterAStopOfTheApp() async throws {
        let (url, plan) = try await file(seconds: 7), shelf = shelf
        try shelf.begin(url, plan: plan)
        try shelf.parts.save(plan.parts(of: url)[0])
        XCTAssertEqual(shelf.parts.recordings().map(\.isClosed), [false])
        try FileManager.default.moveItem(at: url, to: root.appendingPathComponent("gone.wav"))
        XCTAssertEqual(shelf.finish(), [])
        XCTAssertEqual(shelf.parts.recordings().map(\.isClosed), [true])
        XCTAssertEqual(shelf.parts.files(of: plan.id).count, 3)
    }

    /// A newer app can write other bytes for the same sound, for example with a new field.
    func testAnImportOfAnOlderAppGoesOnInANewerOne() async throws {
        let (url, plan) = try await file(seconds: 7), shelf = shelf
        for again in [false, true] {
            try shelf.begin(url, plan: plan)
            var old = try plan.parts(of: url)[0]
            old.header.sound = nil
            try shelf.parts.save(old)
            if again { try shelf.add(url, plan: plan) } else { XCTAssertEqual(shelf.finish(), []) }
            XCTAssertEqual(try shelf.parts.files(of: plan.id).map { try Data(contentsOf: $0) }, try plan.parts(of: url).map { try $0.encoded() })
            try shelf.remove(plan.id)
        }
    }

    /// It can be on its way to the Mac, so its bytes stay.
    func testACompleteImportIsNotWrittenAgain() async throws {
        let (url, plan) = try await file(seconds: 7), shelf = shelf
        try shelf.begin(url, plan: plan)
        for var part in try plan.parts(of: url) {
            part.header.sound = nil
            try shelf.parts.save(part)
        }
        let before = try shelf.parts.files(of: plan.id).map { try Data(contentsOf: $0) }
        try shelf.add(url, plan: plan)
        XCTAssertEqual(try shelf.parts.files(of: plan.id).map { try Data(contentsOf: $0) }, before)
    }

    /// Between the plan and the copy: there is nothing to make it from, and the person must share the file again.
    func testAnImportWithoutItsFileIsToldToThePerson() async throws {
        let (url, plan) = try await file(), shelf = shelf
        try shelf.begin(url, plan: plan)
        try FileManager.default.moveItem(at: shelf.originals.appendingPathComponent(plan.id.uuidString), to: root.appendingPathComponent("gone"))
        XCTAssertEqual(shelf.finish(), [plan])
        XCTAssertFalse(shelf.isReady(plan.id))
        try shelf.add(url, plan: plan)
        XCTAssertEqual(shelf.finish(), [])
        XCTAssertTrue(shelf.isReady(plan.id))
    }

    func testAFailedImportLeavesNothingAndCanBeTriedAgain() async throws {
        let (url, plan) = try await file(seconds: 7), shelf = shelf
        // A file is where the folder of the parts must be.
        try FileManager.default.createDirectory(at: shelf.parts.folder.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: shelf.parts.folder)
        XCTAssertThrowsError(try shelf.add(url, plan: plan))
        XCTAssertEqual(shelf.plans(), [])
        try FileManager.default.removeItem(at: shelf.parts.folder)
        var other = plan
        other.device = "Imported"
        try shelf.add(url, plan: other)
        XCTAssertEqual(shelf.plans(), [other], "nothing of the first try counts")
    }

    func testNothingGoesToTheMacBeforeTheImportIsComplete() async throws {
        let (url, plan) = try await file(seconds: 7), shelf = shelf
        try shelf.begin(url, plan: plan)
        try shelf.parts.save(plan.parts(of: url)[0])
        var next = try await shelf.outbox.next(skipping: shelf.notReady())
        XCTAssertNil(next)
        XCTAssertEqual(shelf.finish(), [])
        next = try await shelf.outbox.next(skipping: shelf.notReady())
        XCTAssertNotNil(next)
    }

    func testARemovalThatWasCutOffGoesOn() async throws {
        let (url, plan) = try await file(), shelf = shelf, plans = root.appendingPathComponent("shelf/plans")
        try shelf.add(url, plan: plan)
        try FileManager.default.moveItem(at: plans.appendingPathComponent("\(plan.id.uuidString).json"), to: plans.appendingPathComponent("\(plan.id.uuidString).removed"))
        let next = try await shelf.outbox.next(skipping: shelf.notReady())
        XCTAssertNil(next)
        XCTAssertEqual(shelf.finish(), [])
        XCTAssertEqual(shelf.parts.files(of: plan.id), [])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: plans.path), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: shelf.originals.appendingPathComponent(plan.id.uuidString).path))
    }

    func testADamagedFileLeavesNothingOnTheShelf() async throws {
        let (url, plan) = try await file(), shelf = shelf
        try Data(repeating: 65, count: 5_000).write(to: url)
        XCTAssertThrowsError(try shelf.add(url, plan: plan))
        XCTAssertEqual(shelf.plans(), [])
        let next = try await shelf.outbox.next()
        XCTAssertNil(next)
    }

    // MARK: Before the person says yes

    func testADraftAsksForWhatTheFileDoesNotSay() async throws {
        let (url, _) = try await file()
        var draft = await ImportDraft.look(at: url)
        XCTAssertTrue(draft.needsTime)
        XCTAssertTrue(draft.waitsForThePerson)
        XCTAssertNil(draft.plan, "never a guess")
        draft.start = start
        XCTAssertEqual([draft.plan?.device, draft.plan?.timeFrom.rawValue], ["Imported", "person"])
        draft.isPlaud = true
        XCTAssertEqual(draft.plan?.device, "Plaud")
        for (before, isOpen) in [(ImportDraft.Before.here, false), (.textOnly, false), (.deleted, false), (.new, true)] {
            draft.before = before
            XCTAssertEqual(draft.plan != nil, isOpen)
        }
        draft.before = .deleted
        draft.again = true
        XCTAssertNotNil(draft.plan)

        let named = await ImportDraft.look(at: try await file("2026-01-02 10-30-00.wav").url)
        XCTAssertEqual(named.plan?.timeFrom, .file)
        try Data("x".utf8).write(to: url)
        let bad = await ImportDraft.look(at: url)
        XCTAssertNotNil(bad.problem)
        XCTAssertNil(bad.plan)
    }

    func testADeletedFileAndARowThatAnOlderAppRemovedComeBackWhenThePersonWants() async throws {
        let store = try LocalLibraryStore(rootURL: library), inbox = RecordingInbox(libraryFolder: library)
        let work = InboxImport(inbox: inbox, store: store, log: PhoneChangeLog(store: store, libraryFolder: library)), (url, plan) = try await file()
        func take(again: Bool) async throws { try await inbox.take(url, plan: plan, again: again, rows: [], importAgain: work.importAgain) }
        try await take(again: false)
        _ = await work.run()
        try await store.delete(id: plan.id) // an older app
        try await take(again: false)
        var result = await work.run()
        XCTAssertEqual(result.created, [plan.id])
        try await inbox.mark(plan.id, as: .deleted)
        _ = await work.run()
        try await take(again: true)
        result = await work.run()
        XCTAssertEqual(result.created, [plan.id])
    }

    // MARK: After the review

    func testAHalfRecordingIsNotHereAndTheFileCompletesIt() async throws {
        let store = try LocalLibraryStore(rootURL: library), inbox = RecordingInbox(libraryFolder: library)
        let work = InboxImport(inbox: inbox, store: store, log: PhoneChangeLog(store: store, libraryFolder: library)), (url, plan) = try await file(seconds: 12)
        _ = await inbox.store(try plan.parts(of: url).prefix(1).map(MadeUpInbox.item))
        var result = await work.run(now: Date().addingTimeInterval(25 * 3_600))
        XCTAssertEqual(result.created, [plan.id], "a day without news")
        var state = try await inbox.state(of: plan.id, rows: [plan.id])
        XCTAssertEqual(state?.place, "library")
        XCTAssertEqual(ImportDraft.before(state, of: plan.sha256), .new)
        try await inbox.take(url, plan: plan, again: false, rows: [plan.id], importAgain: { _ in XCTFail("the row is there") })
        result = await work.run()
        state = try await inbox.state(of: plan.id, rows: [plan.id])
        XCTAssertEqual(ImportDraft.before(state, of: plan.sha256), .here)
        XCTAssertEqual(ImportDraft.before(state, of: "another"), .new)
        let row = await store.recording(id: plan.id)
        XCTAssertEqual(row?.duration ?? 0, 12, accuracy: 0.2)
    }

    func testTheMacCompletesAnImportThatAStopCutOff() async throws {
        let (url, plan) = try await file(seconds: 12), inbox = RecordingInbox(libraryFolder: library), data = try Data(contentsOf: url)
        let count = (data.count + InboxName.pieceBytes - 1) / InboxName.pieceBytes
        for index in 0..<count {
            let piece = Data(data[(index * InboxName.pieceBytes)..<min((index + 1) * InboxName.pieceBytes, data.count)])
            _ = await inbox.store([BundledPage(name: InboxName.piece(recording: plan.id, original: plan.sha256, index: index, count: count).text, sha256: PendantPageLedger.sha256Hex(piece), data: piece)])
        }
        _ = await inbox.store(try plan.parts(of: url).prefix(2).map(MadeUpInbox.item))
        await inbox.finishFiles()
        let contents = try await inbox.contents(of: plan.id)
        XCTAssertTrue(contents.isComplete)
        XCTAssertEqual(contents.headers.map(\.deviceName), ["Plaud", "Plaud", "Plaud", "Plaud"])
        XCTAssertEqual(contents.headers[0].start.wall, start)
    }

    func testADeletedRecordingStaysDeletedWhenTheNewImportFails() async throws {
        let (url, plan) = try await file(), inbox = RecordingInbox(libraryFolder: library)
        try await inbox.add(url, plan: plan)
        try await inbox.mark(plan.id, as: .deleted)
        try Data("x".utf8).write(to: url)
        do { try await inbox.take(url, plan: plan, again: true, rows: [], importAgain: { _ in }); XCTFail("the file is damaged") } catch {}
        let state = try await inbox.state(of: plan.id, rows: [])
        XCTAssertEqual(state?.place, "deleted")
    }

    /// Two MP3 files in one: the length in the head is the one of the first.
    func testAllSoundOfAFileWithAWrongLengthIsTaken() async throws {
        let url = root.appendingPathComponent("two.mp3")
        guard let one = Data(base64Encoded: MadeUpMP3.oneSecond) else { return XCTFail() }
        try (one + one + one).write(to: url)
        let facts = try await SoundFile.look(at: url), plan = ImportPlan(file: facts, start: start, timeFrom: .person, device: "Imported")
        let seconds = try plan.parts(of: url).map(\.header.seconds).reduce(0, +)
        XCTAssertGreaterThan(seconds, 2.8, "the head says \(facts.seconds)")
    }

    @MainActor
    func testTheListOfFiles() async throws {
        struct Full: Error {}
        let (one, _) = try await file("2026-01-02 10-30-00.wav"), copy = root.appendingPathComponent("copy.wav"), (two, _) = try await file("two.wav", hertz: 900)
        try FileManager.default.copyItem(at: one, to: copy)
        let list = ImportDrafts()
        var left: [String] = []
        list.leave = { left.append($0.lastPathComponent) }
        func read() async { for _ in 0..<500 where list.isReading { try? await Task.sleep(for: .milliseconds(10)) } }
        list.open([one])
        list.open([one, copy, two]) // while the first is read
        await read()
        XCTAssertEqual(list.all.map(\.url), [one, two])
        XCTAssertEqual(left, ["copy.wav"], "the same sound with another name")

        // A failure can be tried again, and what the person set stays.
        await list.importAll { _, _ in throw Full() }
        XCTAssertNotNil(list.all[0].failure)
        XCTAssertNotNil(list.all[0].plan)
        XCTAssertNil(list.all[1].failure, "it has no time, so nothing was tried")
        // A row of a file that left the list.
        let row = list.binding(list.all[1]), old = list.all[1]
        row.wrappedValue.isPlaud = true
        XCTAssertTrue(list.all[1].isPlaud)
        list.remove(old)
        XCTAssertEqual(row.wrappedValue.url, two)
        row.wrappedValue.isPlaud = false
        XCTAssertEqual(list.all.count, 1)
        list.open([two])
        await read()
        left = []

        var taken: [String] = []
        list.all[1].start = start
        await list.importAll { draft, _ in taken.append(draft.url.lastPathComponent) }
        XCTAssertEqual(taken, [one, two].map(\.lastPathComponent))
        XCTAssertEqual(list.all, [])

        // Cancel while files are read.
        left = []
        list.open([one, two])
        await Task.yield()
        list.cancel()
        XCTAssertFalse(list.isReading)
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(list.all, [])
        XCTAssertEqual(Set(left), [one.lastPathComponent, "two.wav"])
        list.open([two])
        await read()
        XCTAssertEqual(list.all.map(\.url), [two])
    }
}
