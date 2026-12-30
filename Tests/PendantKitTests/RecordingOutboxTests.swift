import Domain
import Foundation
import XCTest
@testable import PendantKit

final class RecordingOutboxTests: XCTestCase {
    private let id = UUID()
    private var phone = URL(fileURLWithPath: "/"), mac = URL(fileURLWithPath: "/")
    private var store: SoundPartStore { SoundPartStore(folder: phone.appendingPathComponent("parts")) }

    override func setUpWithError() throws { (phone, mac) = (try PageFixtures.makeRoot("OutboxPhone"), try PageFixtures.makeRoot("OutboxMac")) }
    override func tearDown() { for root in [phone, mac] { try? FileManager.default.removeItem(at: root) } }

    private func outbox() -> RecordingOutbox { RecordingOutbox(parts: store, originals: phone.appendingPathComponent("originals"), notes: phone.appendingPathComponent("sent")) }
    private func add(_ count: Int, original: Data? = nil) throws {
        let source = original.map { SoundPart.Original(name: "a.m4a", sha256: PendantPageLedger.sha256Hex($0)) }
        for part in try MadeUpInbox.parts(count, of: id, original: source) { try store.save(part) }
        guard let original, let source else { return }
        let home = phone.appendingPathComponent("originals/\(id.uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try original.write(to: home.appendingPathComponent(source.sha256))
    }
    /// Until nothing waits. Gives back the names that went.
    private func sendAll(_ outbox: RecordingOutbox, to inbox: RecordingInbox) async throws -> [String] {
        var names: [String] = []
        while let bundle = try await outbox.next() {
            XCTAssertLessThanOrEqual(bundle.data.count, PageBundle.maximumBytes)
            names += bundle.names
            try await outbox.apply(try await inbox.store(bundle.data).answer)
            if names.count > 5_000 { XCTFail("it never ends"); break }
        }
        return names
    }

    func testPartsAndThenTheOriginalGoOneTime() async throws {
        let original = Data((0..<5_500_000).map { UInt8(truncatingIfNeeded: $0 &* 31 >> 3) })
        try add(450, original: original)
        let inbox = RecordingInbox(libraryFolder: mac), names = try await sendAll(outbox(), to: inbox)
        XCTAssertEqual(names.count, 451 + 6)
        XCTAssertEqual(Set(names).count, names.count)
        XCTAssertTrue(names.suffix(6).allSatisfy { $0.contains("/original/") })
        let state = try await inbox.states(rows: [])[0]
        XCTAssertTrue(state.isComplete)
        // After a start of the app, nothing goes again.
        let again = try await outbox().next()
        XCTAssertNil(again)
    }

    /// The iPhone's part of the work with the route, the inbox and the import of the Mac. Only the network is missing.
    func testTheWholeWayFromThePartsToOneRowAndItsDeletion() async throws {
        for part in try MadeUpInbox.parts(3, of: id, device: "Ray-Ban Meta") { try store.save(part) }
        let inbox = RecordingInbox(libraryFolder: mac), library = try LocalLibraryStore(rootURL: mac), key = String(repeating: "0f", count: 32)
        let work = InboxImport(inbox: inbox, store: library, log: PhoneChangeLog(store: library, libraryFolder: mac))
        struct Bad: Error {}
        let router = PhoneLinkRouter(key: key, handlers: PhoneLinkHandlers(
            hello: { throw Bad() }, pages: { _ in throw Bad() }, library: { _ in nil }, audio: { _ in nil }, changes: { _ in [] }, log: { _ in }, contact: {},
            recordings: RecordingHandlers(states: { RecordingStates(recordings: try await inbox.states(rows: Set(await library.recordings().map(\.id)))) }, store: { try await inbox.store($0).answer },
                                          delete: { for id in $0 { _ = try await inbox.mark(id, as: .deleted) } }, importAgain: { for id in $0 { try await work.importAgain(id) } })))
        func ask<T: Decodable>(_ method: String, _ target: String, _ body: Data = Data(), as type: T.Type) async throws -> T {
            let head = HTTPRequestHead(method: method, target: target, headers: ["authorization": "Bearer \(key)", "content-length": "\(body.count)", "x-sha256": PendantPageLedger.sha256Hex(body)])
            XCTAssertNil(router.refusal(head))
            guard case .data(let data) = await router.answer(head, body: body).body else { throw Bad() }
            return try PhoneLink.decoder.decode(type, from: data)
        }
        let outbox = outbox(), first = try await outbox.next(), bundle = try XCTUnwrap(first)
        // The same bundle two times: the answer to the first one was lost.
        for _ in 0..<2 {
            let settled = try await outbox.apply(try await ask("POST", "/v1/recordings", bundle.data, as: PagesAnswer.self))
            XCTAssertEqual(settled, 4)
            _ = await work.run()
        }
        var rows = await library.recordings()
        XCTAssertEqual(rows.map(\.id), [id])
        // Then the iPhone plays its own sound for this row.
        XCTAssertEqual(rows[0].clockAnchors.last?.audioOffset ?? 0, store.recordings()[0].audio, accuracy: 0.001)
        try await outbox.apply(try await ask("GET", "/v1/recordings", as: RecordingStates.self).recordings)
        let progress = try await outbox.progress(of: id)
        XCTAssertEqual(progress, .init(waiting: 0, refused: 0, place: "library"))

        _ = try await ask("POST", "/v1/recordings/delete", try PhoneLink.encoder.encode(RecordingIDs(ids: [id])), as: [String: String].self)
        let late = try await ask("POST", "/v1/recordings", bundle.data, as: PagesAnswer.self)
        XCTAssertEqual(Set(late.pages.map(\.problem)), ["deleted"])
        _ = await work.run()
        rows = await library.recordings()
        XCTAssertEqual(rows, [])
    }

    func testThePhoneCopyMayGoOnlyWhenTheMacHasEverythingInItsLibrary() async throws {
        try add(2, original: Data(repeating: 7, count: 100))
        let inbox = RecordingInbox(libraryFolder: mac), outbox = outbox()
        let bundle = try await outbox.next()!
        var may = try await outbox.mayDeleteCopy(of: id, state: RecordingState(id: id, place: "library", hasEnd: true))
        XCTAssertFalse(may, "nothing is confirmed")
        try await outbox.apply(try await inbox.store(bundle.data).answer)
        let arriving = try await inbox.states(rows: [])[0]
        may = try await outbox.mayDeleteCopy(of: id, state: arriving)
        XCTAssertFalse(may, "it is not in the library")
        var there = arriving
        there.place = "library"
        may = try await outbox.mayDeleteCopy(of: id, state: there)
        XCTAssertTrue(may)
        there.originals[0].isWhole = false
        may = try await outbox.mayDeleteCopy(of: id, state: there)
        XCTAssertFalse(may)
        there.originals = []
        may = try await outbox.mayDeleteCopy(of: id, state: there)
        XCTAssertFalse(may, "the Mac does not know the original")
        may = try await outbox.mayDeleteCopy(of: UUID(), state: RecordingState(id: UUID(), place: "library", hasEnd: true))
        XCTAssertFalse(may, "there is nothing here")
    }

    func testARecordingThatRunsDoesNotGo() async throws {
        try add(2)
        let outbox = outbox(), running = try await outbox.next(skipping: [id]), ended = try await outbox.next(skipping: [UUID()])
        XCTAssertNil(running)
        XCTAssertEqual(ended?.names.count, 3)
    }

    func testAWrongHashConfirmsNothing() async throws {
        try add(1)
        let outbox = outbox(), bundle = try await outbox.next()!
        let settled = try await outbox.apply(PagesAnswer(pages: bundle.names.map { PageAnswer(name: $0, sha256: String(repeating: "0", count: 64)) }))
        XCTAssertEqual(settled, 0, "the sender must wait before it tries again")
        let next = try await outbox.next()
        XCTAssertEqual(next?.names, bundle.names)
    }

    func testRefusedItemsDoNotStopTheOthersAndAreNotConfirmed() async throws {
        try add(2)
        let outbox = outbox(), names = try await outbox.next()!.names, other = names.map { PageAnswer(name: $0, problem: "conflict") }
        let settled = try await outbox.apply(PagesAnswer(pages: [other[0], PageAnswer(name: names[1], problem: "notStored"), PageAnswer(name: names[2], problem: "alreadyHere")]))
        XCTAssertEqual(settled, 2)
        let next = try await outbox.next()
        XCTAssertEqual(next?.names, [names[1]])
        let progress = try await outbox.progress(of: id)
        XCTAssertEqual(progress, .init(waiting: 1, refused: 1, place: nil))
    }

    /// But not at each contact, when this Mac refuses it too and has nothing of the recording.
    func testAnotherMacGetsWhatTheOldOneRefused() async throws {
        try add(1)
        let outbox = outbox(), bundle = try await outbox.next()!, name = bundle.names[1]
        let first = try PageBundle.decode(bundle.data)[0]
        try await outbox.apply(PagesAnswer(pages: [PageAnswer(name: first.name, sha256: first.sha256), PageAnswer(name: name, problem: "conflict")]))
        try await outbox.apply([RecordingState(id: id, place: "arriving", hasEnd: false)])
        var next = try await outbox.next()
        XCTAssertNil(next)
        try await outbox.apply([])
        next = try await outbox.next()
        XCTAssertEqual(next?.names, bundle.names)
        try await outbox.apply(PagesAnswer(pages: bundle.names.map { PageAnswer(name: $0, problem: "damaged") }))
        try await outbox.apply([])
        next = try await outbox.next()
        XCTAssertNil(next)
    }

    func testItemsOnTheirWayAreNotSentAgain() async throws {
        try add(2)
        let outbox = outbox(), bundle = try await outbox.next()!
        let next = try await outbox.next(excluding: Set(bundle.names))
        XCTAssertNil(next)
    }

    func testADeletionOnTheMacStopsTheSending() async throws {
        try add(2)
        var next: RecordingOutbox.Bundle?
        for place in ["deleted", "textOnly"] {
            try await outbox().apply([RecordingState(id: id, place: place)])
            next = try await outbox().next()
            XCTAssertNil(next)
            let progress = try await outbox().progress(of: id)
            XCTAssertEqual(progress.place, place)
        }
        XCTAssertEqual(store.files(of: id).count, 3, "the outbox deletes nothing")
        // The person imported it again on the Mac.
        try await outbox().apply([RecordingState(id: id, place: "arriving")])
        next = try await outbox().next()
        XCTAssertNotNil(next)
        try await outbox().apply(PagesAnswer(pages: [PageAnswer(name: "\(id.uuidString)/0", problem: "deleted")]))
        next = try await outbox().next()
        XCTAssertNil(next)
    }

    /// For example another Mac, or a library from a backup.
    func testWhatTheMacLostGoesAgain() async throws {
        try add(3, original: Data(repeating: 7, count: 100))
        _ = try await sendAll(outbox(), to: RecordingInbox(libraryFolder: mac))
        try await outbox().apply([]) // this Mac knows nothing
        var names = try await outbox().next()?.names.count
        XCTAssertEqual(names, 5)
        _ = try await sendAll(outbox(), to: RecordingInbox(libraryFolder: mac))
        let original = PendantPageLedger.sha256Hex(Data(repeating: 7, count: 100))
        try await outbox().apply([RecordingState(id: id, place: "library", missing: [1], hasEnd: true, originals: [.init(sha256: original, missing: [], isWhole: true)])])
        let some = try await outbox().next()?.names
        XCTAssertEqual(some, ["\(id.uuidString)/1"])
        try await outbox().apply([RecordingState(id: id, place: "library", missing: [], hasEnd: false, originals: [.init(sha256: original, missing: [], isWhole: true)])])
        names = try await outbox().next()?.names.count
        XCTAssertEqual(names, 4, "the parts at the end are gone, and nobody knows how many")
    }

    func testANoteThatCannotBeReadOnlySendsAgain() async throws {
        try add(1)
        _ = try await sendAll(outbox(), to: RecordingInbox(libraryFolder: mac))
        try Data("{".utf8).write(to: phone.appendingPathComponent("sent/\(id.uuidString).json"))
        let next = try await outbox().next()
        XCTAssertEqual(next?.names.count, 2)
    }

    func testAFileThatCannotBeReadDoesNotStopTheOthers() async throws {
        try add(2)
        let file = store.files(of: id)[0], old = phone.appendingPathComponent("old")
        try FileManager.default.moveItem(at: file, to: old)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false) // a folder has no bytes
        let names = try await outbox().next()?.names
        XCTAssertEqual(names, ["\(id.uuidString)/1", "\(id.uuidString)/2"])
        let progress = try await outbox().progress(of: id)
        XCTAssertEqual(progress.waiting, 3)
    }

    func testARecordingCanWaitAndCanBeForgotten() async throws {
        try add(2)
        var next = try await outbox().next(skipping: [id])
        XCTAssertNil(next)
        try await outbox().apply(PagesAnswer(pages: [PageAnswer(name: "\(id.uuidString)/0", problem: PageAnswer.Problem.deleted)]))
        next = try await outbox().next()
        XCTAssertNil(next)
        await outbox().forget(id)
        next = try await outbox().next()
        XCTAssertNotNil(next)
    }
}
