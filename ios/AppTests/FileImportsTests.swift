import AVFoundation
import Domain
import PendantKit
import XCTest
@testable import Pendant

@MainActor
final class FileImportsTests: XCTestCase {
    private var root = URL(fileURLWithPath: "/")
    private var inbox: URL { root.appendingPathComponent("Inbox") }

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("imports-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private func sound(_ name: String) throws -> URL {
        let url = inbox.appendingPathComponent(name)
        let file = try AVAudioFile(forWriting: url, settings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1])
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 88_200))
        buffer.frameLength = 88_200
        for at in 0..<88_200 { buffer.floatChannelData![0][at] = 0.3 * sin(Float(at) * 0.06) }
        try file.write(from: buffer)
        return url
    }
    private func until(_ what: () -> Bool) async { for _ in 0..<250 where !what() { try? await Task.sleep(for: .milliseconds(20)) } }
    private func make() async -> FileImports {
        let files = FileImports(session: URLSession(configuration: FakeMac.settings), inboxes: [root.appendingPathComponent("other"), inbox])
        files.open(folder: root.appendingPathComponent("imports"))
        files.appOpened()
        try? await Task.sleep(for: .milliseconds(100))
        return files
    }
    private func add(_ files: FileImports, _ url: URL) async {
        files.take(url)
        await until { files.list.all.count == 1 && !files.list.isReading }
        files.list.all[0].start = Date(timeIntervalSince1970: 1_798_000_000)
        await files.importAll()
    }

    func testAFileFromAnotherAppWaitsForTheTimeAndThenForTheMac() async throws {
        let files = await make(), url = try sound("Talk.m4a"), bytes = try Data(contentsOf: url)
        files.take(url)
        await until { files.list.all.count == 1 }
        XCTAssertTrue(files.isShown)
        XCTAssertTrue(files.list.all[0].waitsForThePerson)
        await files.importAll()
        XCTAssertEqual(files.waiting, [], "without a time nothing is imported")
        files.list.all[0].start = Date(timeIntervalSince1970: 1_798_000_000)
        await files.importAll()
        XCTAssertEqual(files.list.all, [])
        XCTAssertEqual(files.waiting.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "the copy that iOS made")

        // The same file again, also after a new start of the app.
        try bytes.write(to: url)
        let later = await make()
        XCTAssertEqual(later.waiting.count, 1)
        await until { later.list.all.count == 1 }
        XCTAssertEqual(later.list.all.first?.before, .here)
    }

    /// Seen with Share in Files: the copy was in the temporary folder.
    func testKnowsBothFoldersWhereIOSPutsCopies() {
        let paths = FileImports.inboxes.map(\.path)
        XCTAssertTrue(paths.contains { $0.hasSuffix("/Documents/Inbox") })
        XCTAssertTrue(paths.contains { $0.hasSuffix("/tmp/\(Bundle.main.bundleIdentifier!)-Inbox") }, "\(paths)")
    }

    /// iOS ended the app while the import screen was open.
    func testAFileThatNobodyDecidedAboutComesBack() async throws {
        let url = try sound("Talk.m4a"), files = await make()
        await until { !files.list.all.isEmpty }
        XCTAssertTrue(files.isShown)
        XCTAssertEqual(files.list.all.map(\.url.lastPathComponent), ["Talk.m4a"])
        files.list.cancel()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testAFileOutsideTheFolderOfIOSIsNotDeleted() async throws {
        let files = await make(), url = root.appendingPathComponent("mine.m4a")
        try FileManager.default.moveItem(at: sound("x.m4a"), to: url)
        await add(files, url)
        XCTAssertEqual(files.waiting.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }

    /// Everything goes the way of the app: `SoundLink` asks the Mac, and `Uploader` sends.
    private func connect(_ files: FileImports, _ made: MadeUpPages, shown: @escaping () -> Set<UUID> = { [] }) throws -> (SoundLink, Uploader) {
        let link = SoundLink(parts: SoundPartStore(folder: made.file("glasses")), folder: made.folder, settings: settings) { nil }
        link.sources[SoundLink.imports] = files.source
        link.statesCame = { [weak files] in await files?.statesCame($0) }
        files.shown = shown
        let uploader = Uploader(journal: Journal(), bundles: made.file("bundles"), sounds: SoundUploads(folder: made.file("sound-bundles")),
                                makeSession: { URLSession(configuration: FakeMac.settings, delegate: $0, delegateQueue: .main) })
        (uploader.isAllowed, uploader.macIsReady, uploader.link) = (true, true, FakeMac.link)
        uploader.sounds.isAllowed = { link.macTakesSound == true }
        uploader.sounds.macHasNoInbox = { link.macHasNoInbox() }
        uploader.sounds.sources = link.sources
        link.changed = { uploader.sounds.lookAgain(); uploader.send() }
        uploader.start(ledger: made.ledger, queue: try UploadQueue(file: made.file("confirmed")), newestPage: nil)
        return (link, uploader)
    }
    private let settings = UserDefaults(suiteName: "FileImportsTests")!
    private let client = MacClient(FakeMac.link, session: URLSession(configuration: FakeMac.settings))
    private func isIdle(_ uploader: Uploader) -> Bool { !uploader.sounds.mayHaveMore && uploader.sounds.open == nil && uploader.sounds.work == nil }

    private struct MacState { var state: RecordingState?; var posts = 0; var isOld = false; var problem: String? }
    private typealias Mac = Locked<MacState>
    private func mac(_ id: UUID, _ sha: String) -> Mac {
        let mac = Mac(MacState())
        FakeMac.answer = { request, body in
            guard request.url?.path == "/v1/recordings", !mac.isOld else { return (404, Data()) }
            guard request.httpMethod == "POST" else { return (200, try! PhoneLink.encoder.encode(RecordingStates(recordings: mac.state.map { [$0] } ?? []))) }
            mac.posts += 1
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-SHA256"), PendantPageLedger.sha256Hex(body))
            if let problem = mac.problem { return FakeMac.store(body) { _ in problem } }
            mac.state = RecordingState(id: id, place: "arriving", hasEnd: true, originals: [.init(sha256: sha, missing: [], isWhole: true)])
            return FakeMac.store(body)
        }
        return mac
    }

    /// The states and the store are those of the Mac's answers.
    func testTheCopyStaysUntilTheListShowsTheRecordingOfTheMac() async throws {
        settings.removePersistentDomain(forName: "FileImportsTests")
        let files = await make(), made = try MadeUpPages()
        await add(files, try sound("Talk.m4a"))
        let id = files.waiting[0].id, mac = mac(id, files.waiting[0].plan.sha256)
        nonisolated(unsafe) var shown: Set<UUID> = []
        let (link, uploader) = try connect(files, made) { shown }
        mac.isOld = true
        await link.talk(client)
        XCTAssertEqual(link.macTakesSound, false)
        XCTAssertEqual(files.waiting[0].text(hasLink: true, macTakesSound: false), "Only on this iPhone. Update Chinwaggle on your Mac.")
        XCTAssertEqual(mac.posts, 0)

        mac.isOld = false
        await link.talk(client)
        XCTAssertEqual(files.waiting[0].text(hasLink: true, macTakesSound: true), "Waits for the Mac")
        await until { mac.posts == 1 && isIdle(uploader) }
        await files.look()
        XCTAssertEqual(files.waiting.map(\.progress?.waiting), [0])
        XCTAssertEqual(files.waiting[0].text(hasLink: true, macTakesSound: true), "The Mac has the file. It makes the recording.")
        mac.state?.place = "library"
        await link.talk(client)
        XCTAssertEqual(files.waiting.count, 1, "the new library did not come yet, so this is its only row")
        shown = [id]
        await link.talk(client)
        XCTAssertEqual(files.waiting, [])
        await until { isIdle(uploader) }
        XCTAssertEqual(mac.posts, 1)
    }

    /// Another copy, imported again without contact to the Mac, never went out: the person must see why.
    func testADeletionOnTheMacRemovesOnlyACopyThatWentThere() async throws {
        for place in ["deleted", "textOnly"] {
            for wentOut in [false, true] {
                settings.removePersistentDomain(forName: "FileImportsTests")
                let files = await make(), made = try MadeUpPages()
                await add(files, try sound("Talk.m4a"))
                let id = files.waiting[0].id, mac = mac(id, files.waiting[0].plan.sha256)
                let (link, uploader) = try connect(files, made) { [id] } // the old library still shows it
                if wentOut {
                    await link.talk(client)
                    await until { mac.posts == 1 && isIdle(uploader) }
                }
                mac.state = RecordingState(id: id, place: place)
                await link.talk(client)
                await until { isIdle(uploader) }
                XCTAssertEqual(mac.posts, wentOut ? 1 : 0)
                XCTAssertEqual(files.waiting.map { $0.text(hasLink: true, macTakesSound: true) }, wentOut ? [] : ["You deleted this recording on the Mac."], place)
                XCTAssertEqual(files.behind([id]).count, wentOut ? 0 : 1, "its row is hidden, so a notice must lead to it")
                if !wentOut { await files.removeWaiting(id) }
            }
        }
    }

    /// The Mac makes its row from the sound. The original can need much longer.
    func testAFileThatIsPartlyOnTheMacIsStillToldBesideTheRowOfTheMac() async throws {
        let files = await make(), made = try MadeUpPages()
        await add(files, try sound("Talk.m4a"))
        let id = files.waiting[0].id
        XCTAssertEqual(files.behind([]).count, 0, "it has its own row")
        XCTAssertEqual(files.behind([id]).map(\.id), [id])
        let mac = mac(id, files.waiting[0].plan.sha256)
        settings.removePersistentDomain(forName: "FileImportsTests")
        let (link, uploader) = try connect(files, made)
        await link.talk(client)
        await until { mac.posts == 1 && isIdle(uploader) }
        await files.look()
        XCTAssertEqual(files.behind([id]).count, 0, "the Mac has everything, and the copy goes at the next contact")
    }

    /// The confirmed names are those of the Mac before.
    func testAnotherMacThatWasNotAskedYetHasNothing() async throws {
        let files = await make(), made = try MadeUpPages()
        await add(files, try sound("Talk.m4a"))
        let mac = mac(files.waiting[0].id, files.waiting[0].plan.sha256)
        settings.removePersistentDomain(forName: "FileImportsTests")
        let (link, uploader) = try connect(files, made)
        await link.talk(client)
        await until { mac.posts == 1 && isIdle(uploader) }
        await files.look()
        XCTAssertEqual(files.waiting[0].text(hasLink: true, macTakesSound: link.macTakesSound), "The Mac has the file. It makes the recording.")
        link.linkChanged()
        XCTAssertEqual(files.waiting[0].text(hasLink: true, macTakesSound: link.macTakesSound), "Waits for the Mac")
        XCTAssertEqual(SoundLink.place(.init(waiting: 0, refused: 0, place: "library"), hasLink: true, macTakesSound: nil), "The sound waits for the Mac.")
    }

    func testAnImportThatIsNotCompleteDoesNotGo() async throws {
        settings.removePersistentDomain(forName: "FileImportsTests")
        let files = await make(), made = try MadeUpPages()
        await add(files, try sound("Talk.m4a"))
        let id = files.waiting[0].id, mac = mac(id, files.waiting[0].plan.sha256)
        let shelf = ImportShelf(folder: root.appendingPathComponent("imports"))
        try FileManager.default.removeItem(at: XCTUnwrap(shelf.parts.files(of: id).last)) // the end
        let (link, uploader) = try connect(files, made)
        await link.talk(client)
        await until { isIdle(uploader) }
        XCTAssertEqual(mac.posts, 0)
        XCTAssertEqual(files.waiting[0].text(hasLink: true, macTakesSound: true), "The import is not complete yet.")
    }

    /// Notes of the glasses are small and only on this iPhone. A file can have gigabytes.
    func testNotesOfTheGlassesGoBeforeFiles() { XCTAssertLessThan(SoundLink.glasses, SoundLink.imports) }

    func testAWaitingFileHasOneRowInTheListAlsoWhenTheMacHasIt() async throws {
        let files = await make()
        await add(files, try sound("Talk with the team.m4a"))
        let id = files.waiting[0].id
        func rows(_ all: [LibraryRecording], hidden: Set<UUID> = [], _ search: String = "") -> [LibraryDays.Row] { LibraryDays.days(all, [], files: files.waiting, hidden: hidden, search: search).flatMap(\.rows) }
        XCTAssertEqual(rows([]).map(\.title), ["Talk with the team"])
        XCTAssertEqual(rows([]).map(\.device), [files.waiting[0].plan.device])
        XCTAssertEqual(rows([]).map(\.start), [files.waiting[0].plan.start])
        XCTAssertEqual(rows([], "team").count, 1)
        XCTAssertEqual(rows([], "budget").count, 0)
        XCTAssertEqual(rows([LibraryRecording(id: id, title: "From the Mac", source: .imported, startedAt: Date())]).map(\.title), ["From the Mac"])
        XCTAssertEqual(rows([], hidden: [id]).count, 0)
    }
}
