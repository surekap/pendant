import Domain
import PendantKit
import XCTest
@testable import Pendant

/// The iPhone's side with a Mac in memory, which answers as `RecordingInbox` does. That one is not in the package for iOS:
/// `RecordingOutboxTests.testTheWholeWayFromTheParts…` sends the same bundles to the real inbox, route and import.
@MainActor
final class SoundLinkTests: XCTestCase {
    private final class Mac: @unchecked Sendable {
        private let lock = NSLock()
        private var parts: [UUID: [Int: SoundPart]] = [:], marked: Set<UUID> = [], imported: Set<UUID> = [], library: Set<UUID> = [], requests: [String] = []
        private var answersWith = 200, hasNoInbox = false

        var status: Int { get { lock.withLock { answersWith } } set { lock.withLock { answersWith = newValue } } }
        var isOld: Bool { get { lock.withLock { hasNoInbox } } set { lock.withLock { hasNoInbox = newValue } } }
        var asked: [String] { lock.withLock { requests } }
        var rows: Set<UUID> { lock.withLock { library } }

        /// The Mac imports about 5 seconds after the last part.
        func run() {
            lock.withLock {
                library.subtract(marked)
                for (id, all) in parts where !marked.contains(id) && !imported.contains(id) && Self.isWhole(all) {
                    imported.insert(id)
                    library.insert(id)
                }
            }
        }
        /// An older app deleted the row.
        func loseRow(_ id: UUID) { lock.withLock { _ = library.remove(id) } }

        private static func missing(_ all: [Int: SoundPart]) -> [Int] { (0...(all.keys.max() ?? 0)).filter { all[$0] == nil } }
        private static func hasEnd(_ all: [Int: SoundPart]) -> Bool { all.keys.max().flatMap { all[$0] }?.header.end != nil }
        private static func isWhole(_ all: [Int: SoundPart]) -> Bool { hasEnd(all) && missing(all).isEmpty }

        func answer(_ request: URLRequest, _ body: Data) -> (Int, Data) {
            lock.withLock {
                let path = request.url!.path, isPost = request.httpMethod == "POST"
                requests.append("\(request.httpMethod!) \(path)")
                if answersWith != 200 { return (answersWith, Data()) }
                if hasNoInbox, path.hasPrefix("/v1/recordings") { return (404, Data()) }
                if isPost, path == "/v1/recordings", request.value(forHTTPHeaderField: "X-SHA256") != PendantPageLedger.sha256Hex(body) { return (422, Data()) }
                func ids() -> [UUID] { try! PhoneLink.decoder.decode(RecordingIDs.self, from: body).ids }
                switch path {
                case "/v1/recordings" where isPost: return take(body)
                case "/v1/recordings": return Self.json(RecordingStates(recordings: Set(parts.keys).union(marked).map(state)))
                case "/v1/recordings/delete":
                    marked.formUnion(ids())
                    for id in ids() { parts[id] = nil }
                    return Self.json([String: String]())
                case "/v1/recordings/import-again":
                    imported.subtract(ids())
                    return Self.json([String: String]())
                case "/v1/library":
                    return Self.json(LibrarySnapshot(revision: "\"\(requests.count)\"", recordings: library.map { LibraryRecording(id: $0, title: "", source: .imported, startedAt: Date()) }, importedPages: [:]))
                default: return (404, Data())
                }
            }
        }
        private func take(_ body: Data) -> (Int, Data) {
            Self.json(PagesAnswer(pages: try! PageBundle.decode(body).map { item in
                guard let name = InboxName(item.name), case .part(let id, let number) = name else { return PageAnswer(name: item.name, problem: "badName") }
                if marked.contains(id) { return PageAnswer(name: item.name, problem: "deleted") }
                guard let part = try? SoundPart(decoding: item.data) else { return PageAnswer(name: item.name, problem: "damaged") }
                parts[id, default: [:]][number] = part
                return PageAnswer(name: item.name, sha256: PendantPageLedger.sha256Hex(item.data))
            }))
        }
        private func state(_ id: UUID) -> RecordingState {
            if marked.contains(id) { return RecordingState(id: id, place: "deleted") }
            let all = parts[id] ?? [:]
            return RecordingState(id: id, place: !imported.contains(id) ? "arriving" : library.contains(id) ? "library" : "notInLibrary", missing: Self.missing(all), hasEnd: Self.hasEnd(all))
        }
        private static func json(_ value: some Encodable) -> (Int, Data) { (200, try! PhoneLink.encoder.encode(value)) }
    }

    private var made: MadeUpPages!
    private var mac: Mac!
    private var gone: [Set<UUID>] = []
    private let settings = UserDefaults(suiteName: "SoundLinkTests")!
    private let client = MacClient(FakeMac.link, session: URLSession(configuration: FakeMac.settings))
    private var store: SoundPartStore { SoundPartStore(folder: made.file("glasses")) }

    override func setUp() async throws {
        settings.removePersistentDomain(forName: "SoundLinkTests")
        (made, gone, FakeMac.headers) = (try MadeUpPages(), [], [:])
        mac = Mac()
        FakeMac.answer = { [mac] in mac!.answer($0, $1) }
    }

    private func until(_ what: () -> Bool) async { for _ in 0..<250 where !what() { try? await Task.sleep(for: .milliseconds(20)) } }
    private func record(_ seconds: Int = 6, ago: TimeInterval = 100) throws -> UUID {
        let id = UUID(), store = store, writer = try SoundPartWriter(recording: id) { try store.save($0) }, start = GlassesClock.now.adding(-ago)
        for second in 0..<seconds { try writer.add(SoundBuffer(samples: (0..<16_000).map { 0.3 * sin(Float($0) / 5) }, start: start.adding(Double(second)), inputRate: 16_000, latency: 0)) }
        try writer.end(.person, at: start.adding(Double(seconds)))
        return id
    }
    /// With the deletions as `Glasses` does them.
    private func link() async -> SoundLink {
        let link = SoundLink(parts: store, folder: made.folder, settings: settings) { nil }
        link.open()
        link.deletedOnTheMac = { [weak self] ids in
            guard let self else { return }
            gone.append(ids)
            for id in ids { try? store.delete(id) }
        }
        await link.take(store.recordings().map(\.id))
        return link
    }
    private func uploader(_ link: SoundLink) throws -> Uploader {
        let uploader = Uploader(journal: Journal(), bundles: made.file("bundles"), sounds: SoundUploads(folder: made.file("sound-bundles")),
                                makeSession: { URLSession(configuration: FakeMac.settings, delegate: $0, delegateQueue: .main) })
        (uploader.isAllowed, uploader.macIsReady, uploader.link) = (true, true, FakeMac.link)
        uploader.sounds.isAllowed = { link.macTakesSound == true }
        uploader.sounds.macHasNoInbox = { link.macHasNoInbox() }
        uploader.sounds.sources = link.sources
        link.changed = { uploader.sounds.lookAgain(); uploader.send() }
        uploader.start(ledger: made.ledger, queue: try UploadQueue(file: made.file("confirmed")), newestPage: nil)
        return uploader
    }
    /// One contact, and all sound that waits.
    private func sync(_ link: SoundLink, _ uploader: Uploader) async {
        await link.talk(client)
        await until { !uploader.sounds.mayHaveMore && uploader.sounds.open == nil && uploader.sounds.work == nil }
        mac.run()
        await link.talk(client)
    }

    func testRecordingsArriveOneTimeEach() async throws {
        let one = try record(), two = try record(3, ago: 50), link = await link(), uploader = try uploader(link)
        XCTAssertEqual(link.waiting, 2)
        uploader.send()
        XCTAssertNil(uploader.sounds.work, "nothing goes before the Mac said that it has an inbox")
        await sync(link, uploader)
        var rows = mac.rows
        XCTAssertEqual(rows, [one, two])
        XCTAssertEqual(link.progress[one], .init(waiting: 0, refused: 0, place: "library"))
        XCTAssertEqual(link.waiting, 0)
        XCTAssertEqual(gone, [])
        XCTAssertEqual(store.recordings().count, 2, "the sound stays on the iPhone")
        await sync(link, uploader)
        rows = mac.rows
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(mac.asked.count { $0 == "POST /v1/recordings" }, 1)
    }

    func testADamagedPartIsNotTakenAndTheRestIsNotLost() async throws {
        let id = try record(16), file = store.files(of: id)[1]
        try Data("damaged".utf8).write(to: file)
        let link = await link(), uploader = try uploader(link)
        await sync(link, uploader)
        XCTAssertEqual(link.progress[id]?.refused, 1)
        XCTAssertEqual(link.progress[id]?.waiting, 0)
        XCTAssertEqual(SoundLink.line(link.progress[id]), "The Mac did not take all of it")
        XCTAssertEqual(store.files(of: id).count, 5)
    }

    func testAnOlderMacChangesNothing() async throws {
        let id = try record(), link = await link(), uploader = try uploader(link)
        mac.isOld = true
        try link.willDelete(UUID())
        await link.talk(client)
        XCTAssertEqual(link.macTakesSound, false)
        XCTAssertNil(uploader.sounds.work)
        XCTAssertEqual(SoundLink.place(link.progress[id], hasLink: true, macTakesSound: link.macTakesSound), "Only on this iPhone. Update Chinwaggle on your Mac. Then this recording can go there.")
        // The Mac is newer now, also after a new start of this app.
        mac.isOld = false
        let later = await self.link()
        XCTAssertEqual(later.macTakesSound, false)
        await sync(later, try self.uploader(later))
        let rows = mac.rows
        XCTAssertEqual(rows, [id])
        XCTAssertEqual(try SoundDeletions(file: made.file("deleted-sounds.json")).ids, [], "the deletion waited too")
    }

    func testWithoutAGoodAnswerNothingChanges() async throws {
        let id = try record(), link = await link()
        for status in [500, 503, 401, 304] {
            mac.status = status
            try link.willDelete(UUID())
            await link.talk(client)
            XCTAssertNil(link.macTakesSound, "\(status)")
            XCTAssertEqual(link.progress[id], .init(waiting: 3, refused: 0, place: nil))
        }
        XCTAssertEqual(try SoundDeletions(file: made.file("deleted-sounds.json")).ids.count, 4)
        XCTAssertEqual(gone, [])
    }

    func testOnlyADeletionByAPersonOnTheMacRemovesTheSoundHere() async throws {
        let ids = try (0..<7).map { _ in try record(1) }, link = await link()
        let states = Locked<[RecordingState]>([])
        FakeMac.answer = { _, _ in (200, try! PhoneLink.encoder.encode(RecordingStates(recordings: states.value))) }
        await link.talk(client) // a Mac that has nothing
        XCTAssertEqual(gone, [])
        states.value = zip(ids, ["arriving", "library", "notInLibrary", "problem", "somethingNew", "deleted", "textOnly"]).map { RecordingState(id: $0, place: $1) }
        await link.talk(client)
        XCTAssertEqual(gone, [[ids[5], ids[6]]])
        XCTAssertEqual(Set(store.recordings().map(\.id)), Set(ids[..<5]))
    }

    func testAMacThatForgotEverythingGetsEverythingAgain() async throws {
        let id = try record(), link = await link(), uploader = try uploader(link)
        await sync(link, uploader)
        mac = Mac()
        FakeMac.answer = { [mac] in mac!.answer($0, $1) }
        await sync(link, uploader)
        let rows = mac.rows
        XCTAssertEqual(rows, [id])
        XCTAssertEqual(gone, [])
    }

    /// Its bundle is on its way to the Mac when the person deletes it.
    func testADeletionHereReachesTheMacAndNothingComesBack() async throws {
        let id = try record(), other = try record(2), link = await link(), bundle = try await RecordingOutbox(parts: store, notes: made.file("x")).next()!
        let uploader = try uploader(link)
        await sync(link, uploader)
        try link.willDelete(id)
        let later = await self.link()
        XCTAssertEqual([link.deletedHere, later.deletedHere], [[id], [id]], "the library here can have it until the next contact, also after a start")
        XCTAssertEqual(try SoundDeletions(file: made.file("deleted-sounds.json")).ids, [id], "it is on the disk before the sound goes")
        try store.delete(id)
        await link.take(store.recordings().map(\.id))
        await sync(link, uploader)
        XCTAssertEqual(try SoundDeletions(file: made.file("deleted-sounds.json")).ids, [])
        var late = FakeMac.link.request(FakeMac.link.recordings, "POST")
        late.setValue(bundle.sha256, forHTTPHeaderField: "X-SHA256")
        _ = mac.answer(late, bundle.data)
        await sync(link, uploader)
        let rows = mac.rows
        XCTAssertEqual(rows, [other])
        XCTAssertEqual(store.recordings().map(\.id), [other])
    }

    func testTheSoundHereFitsOnlyWhenTheMacHasAllOfIt() {
        func row(_ audio: TimeInterval?) -> LibraryRecording {
            LibraryRecording(title: "", source: .imported, startedAt: Date(), clockAnchors: audio.map { [ClockAnchor(audioOffset: 0, wallTime: Date()), ClockAnchor(audioOffset: $0, wallTime: Date())] } ?? [])
        }
        XCTAssertTrue(SoundLink.fits(75, row(75)))
        XCTAssertFalse(SoundLink.fits(75, row(70)))
        XCTAssertFalse(SoundLink.fits(75, row(nil)))
    }

    func testARowThatIsGoneWithoutADeletionComesBackOnlyOnAWish() async throws {
        let id = try record(), link = await link(), uploader = try uploader(link)
        await sync(link, uploader)
        mac.loseRow(id)
        await sync(link, uploader)
        var rows = mac.rows
        XCTAssertEqual(rows.count, 0)
        XCTAssertEqual(gone, [], "nobody deleted it")
        XCTAssertEqual(SoundLink.line(link.progress[id]), "Not in the library of the Mac")
        let wrong = await link.importAgain(id, client)
        XCTAssertNil(wrong)
        mac.run()
        rows = mac.rows
        XCTAssertEqual(rows, [id])
    }

    /// A row that was deleted on the Mac must not show as the iPhone's for a moment.
    func testTheStatesComeBeforeTheLibrary() async throws {
        let link = await link(), library = LibraryStore()
        library.makeClient = { [client] _ in client }
        library.link = FakeMac.link
        library.beforeLibrary = { await link.talk($0) }
        library.open(folder: made.folder)
        library.refresh()
        await until { library.hasLibrary && !library.isRefreshing }
        XCTAssertEqual(mac.asked, ["GET /v1/recordings", "GET /v1/library"])
    }

    func testTheWordsForEachPlace() {
        func text(_ waiting: Int, _ refused: Int = 0, _ place: String? = nil, hasLink: Bool = true, takes: Bool? = true) -> String {
            SoundLink.place(.init(waiting: waiting, refused: refused, place: place), hasLink: hasLink, macTakesSound: takes)
        }
        XCTAssertEqual(text(3, hasLink: false), "The sound and the text are only on this iPhone.")
        XCTAssertEqual(text(3), "The sound waits for the Mac.")
        XCTAssertEqual(text(3, takes: nil), "The sound waits for the Mac.")
        XCTAssertEqual(text(0, 0, "arriving"), "The Mac has the sound. The recording comes here with its text.")
        XCTAssertEqual(text(0, 1), "The Mac did not take 1 part of the sound. All of it stays on this iPhone.")
        XCTAssertEqual(text(0, 0, "notInLibrary"), "This recording is not in the library of the Mac any more. Its sound is on this iPhone.")
        XCTAssertNil(SoundLink.line(.init(waiting: 3, refused: 0, place: "arriving")))
        XCTAssertNil(SoundLink.line(nil))
    }
}
