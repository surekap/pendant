import Domain
import Foundation
import XCTest
@testable import PendantKit

/// A session goes the whole way: the store of the iPhone, the outbox, the inbox and the library.
final class AssistantSessionInboxTests: XCTestCase {
    private var root = URL(fileURLWithPath: "/")
    private var inbox: RecordingInbox!, store: LocalLibraryStore!, work: InboxImport!

    override func setUpWithError() throws {
        root = try PageFixtures.makeRoot("AssistantInbox")
        inbox = RecordingInbox(libraryFolder: root)
        store = try LocalLibraryStore(rootURL: root)
        work = InboxImport(inbox: inbox, store: store, log: PhoneChangeLog(store: store, libraryFolder: root))
    }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private let session: AssistantSession = {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var one = AssistantSession.Turn(asked: start, question: "What did we say about tea?", start: .spoken), two = AssistantSession.Turn(asked: start.addingTimeInterval(20), question: "And coffee?", start: .typed)
        (one.answer, one.ended, one.usedDraft) = ("Green tea.", start.addingTimeInterval(4), true)
        two.problem = "cut"
        return AssistantSession(provider: .claude, model: "m", turns: [one, two])
    }()

    private func send() async throws -> RecordingOutbox {
        let phone = SoundPartStore(folder: root.appendingPathComponent("phone")), part = try XCTUnwrap(session.part())
        try phone.save(part)
        XCTAssertEqual(try SoundPart(decoding: part.encoded()).header.session, part.header.session)
        let outbox = RecordingOutbox(parts: phone, notes: root.appendingPathComponent("sent")), next = try await outbox.next(), bundle = try XCTUnwrap(next)
        let settled = try await outbox.apply(try await inbox.store(bundle.data).answer)
        XCTAssertEqual(settled, 1)
        return outbox
    }
    private func place() async throws -> String? { try await inbox.states(rows: Set(store.recordings().map(\.id))).first?.place }

    func testASessionBecomesAPrivateRowWithoutSound() async throws {
        let outbox = try await send()
        let before = try await place()
        XCTAssertEqual(before, RecordingState.Place.arriving)
        let result = await work.run(), found = await store.recording(id: session.id), row = try XCTUnwrap(found)
        XCTAssertEqual(result, .init(created: [session.id]))
        XCTAssertNil(row.mediaRelativePath)
        XCTAssertTrue(row.isPrivate)
        XCTAssertEqual(row.processingState, .ready)
        XCTAssertTrue(row.skipTranscription)
        XCTAssertFalse(row.hasUnnamedSpeakers)
        XCTAssertEqual([row.title, row.deviceName], ["What did we say about tea?", "Assistant"])
        XCTAssertEqual(row.transcriptSegments.map(\.text), ["What did we say about tea?", "Green tea.\n(From a draft.)", "And coffee?", "(Not complete.)"])
        XCTAssertEqual(row.transcriptSegments.map(\.startTime), [0, 4, 20, 20])
        let again = await work.run()
        XCTAssertEqual(again, .init())
        let states = try await inbox.states(rows: [session.id])
        XCTAssertEqual(states.first?.place, RecordingState.Place.library)
        try await outbox.apply(states)
        let left = try await outbox.next()
        XCTAssertNil(left)
    }

    func testTheMarkThatAPersonRemovedStaysAway() async throws {
        _ = try await send()
        _ = await work.run()
        try await store.update(id: session.id) { $0.setPrivate(false) }
        let again = await work.run()
        XCTAssertEqual(again, .init())
        let row = await store.recording(id: session.id)
        XCTAssertEqual(row?.isPrivate, false)
    }

    /// The folder of the library must stay: a session has no path.
    func testADeletionTakesTheRowAndNothingElse() async throws {
        _ = try await send()
        _ = await work.run()
        let deletion = await work.beginDeletion([session.id], as: .deleted)
        XCTAssertEqual(deletion.marked, [session.id])
        _ = await work.run()
        let row = await store.recording(id: session.id), place = try await place()
        XCTAssertNil(row)
        XCTAssertEqual(place, RecordingState.Place.deleted)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("library.json").path))
    }

    func testARowThatAnOlderAppDeletedStaysAwayUntilAPersonAsks() async throws {
        _ = try await send()
        _ = await work.run()
        try await store.delete(id: session.id)
        let again = await work.run(), gone = try await place()
        XCTAssertEqual(again, .init())
        XCTAssertEqual(gone, RecordingState.Place.notInLibrary)
        try await work.importAgain(session.id)
        let result = await work.run()
        XCTAssertEqual(result.created, [session.id])
    }

    /// The app ended between the row and the note.
    func testACrashAfterTheRowMakesNoSecondOne() async throws {
        _ = try await send()
        try await inbox.noteTextRow(isSaved: false, device: "Assistant", for: session.id)
        let part = try XCTUnwrap(session.part()), note = try await inbox.note(session.id)
        try await store.create(InboxImport.row(session.id, part.header.session!, part.header, note))
        let result = await work.run(), all = try await store.recordings()
        XCTAssertEqual(result, .init())
        XCTAssertEqual(all.count, 1)
        let place = try await place()
        XCTAssertEqual(place, RecordingState.Place.library)
    }

    func testAPartWithoutASessionKeepsItsBytes() throws {
        let bytes = try MadeUpInbox.parts(1, of: UUID(), device: nil)[0].encoded()
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("session"))
        XCTAssertEqual(try SoundPart(decoding: bytes).encoded(), bytes)
    }
}
