import Domain
import PendantKit
import XCTest
@testable import Pendant

/// Pages and sound together. A problem with sound must never stop a page.
@MainActor
final class SoundUploadTests: XCTestCase {
    private var made: MadeUpPages!
    private var store: SoundPartStore { SoundPartStore(folder: made.file("sound")) }
    private var hasInbox = true, running: UUID?, uploaders: [Uploader] = []
    nonisolated private static let asked = Locked<[String]>([])
    override func setUp() async throws {
        (made, Self.asked.value) = (try MadeUpPages(), [])
        UserDefaults.standard.removeObject(forKey: "Phone.wrongKey")
    }
    override func tearDown() async throws {
        for uploader in uploaders { await uploader.endOfTest() }
        UserDefaults.standard.removeObject(forKey: "Phone.wrongKey")
    }

    private func until(_ what: () -> Bool) async { for _ in 0..<250 where !what() { try? await Task.sleep(for: .milliseconds(20)) } }
    private var sent: Int { Self.asked.value.count { $0 == "/v1/recordings" } }

    /// The bytes mean nothing here.
    @discardableResult private func sound(_ parts: Int) throws -> UUID {
        let id = UUID(), home = store.folder.appendingPathComponent(id.uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        for number in 0..<parts { try Data("\(id) \(number)".utf8).write(to: home.appendingPathComponent(String(format: "%08d.part", number))) }
        return id
    }

    private func answer(pages: Int = 200, sound: @escaping @Sendable (Data) -> (Int, Data)) {
        FakeMac.answer = { request, body in
            Self.asked.value.append(request.url!.path)
            return request.url!.path == "/v1/pages" ? (pages == 200 ? FakeMac.store(body) : (pages, Data())) : sound(body)
        }
    }

    private func outbox() -> RecordingOutbox { RecordingOutbox(parts: store, notes: made.file("sent")) }
    private func uploader(_ pages: [PendantPageRecord] = [], outbox: RecordingOutbox? = nil) throws -> Uploader {
        let uploader = Uploader(journal: Journal(), bundles: made.file("bundles"), sounds: SoundUploads(folder: made.file("sound-bundles")),
                                makeSession: { URLSession(configuration: FakeMac.settings, delegate: $0, delegateQueue: .main) })
        (uploader.isAllowed, uploader.macIsReady, uploader.link) = (true, true, FakeMac.link)
        uploader.sounds.isAllowed = { self.hasInbox }
        uploader.sounds.macHasNoInbox = { self.hasInbox = false }
        uploader.sounds.sources = ["glasses": SoundSource(outbox: outbox ?? self.outbox()) { self.running }]
        var queue = try UploadQueue(file: made.file("confirmed"))
        queue.add(pages)
        uploader.start(ledger: made.ledger, queue: queue, newestPage: nil)
        uploaders.append(uploader)
        return uploader
    }
    private func isIdle(_ uploader: Uploader) -> Bool { uploader.sounds.open == nil && uploader.sounds.work == nil }

    func testPagesGoFirstAndThenAllSoundOneBundleAtATime() async throws {
        let id = try sound(900), outbox = outbox()
        let names = Locked<[String]>([])
        answer { body in
            names.value += try! PageBundle.decode(body).map(\.name)
            return FakeMac.store(body)
        }
        let uploader = try uploader(try made.pages(0..<900), outbox: outbox)
        await until { uploader.waiting == 0 && !uploader.sounds.mayHaveMore && isIdle(uploader) }
        XCTAssertEqual(Self.asked.value, Array(repeating: "/v1/pages", count: 3) + Array(repeating: "/v1/recordings", count: 3))
        XCTAssertEqual(names.value, (0..<900).map { "\(id.uuidString)/\($0)" })
        let progress = try await outbox.progress(of: id)
        XCTAssertEqual([progress.waiting, progress.refused], [0, 0])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: made.file("sound-bundles").path), [])
    }

    func testARecordingGoesAfterItsEnd() async throws {
        running = try sound(3)
        answer { FakeMac.store($0) }
        let uploader = try uploader()
        await until { !uploader.sounds.mayHaveMore && isIdle(uploader) }
        XCTAssertEqual(sent, 0)
        running = nil
        uploader.sounds.lookAgain()
        uploader.send()
        await until { sent == 1 && isIdle(uploader) }
        XCTAssertEqual(sent, 1)
    }

    func testAnOlderMacStopsOnlyTheSound() async throws {
        try sound(3)
        answer { _ in (404, Data()) }
        let uploader = try uploader()
        await until { !hasInbox }
        XCTAssertFalse(uploader.isPausing)
        _ = uploader.add(try made.pages(0..<100))
        uploader.send()
        await until { uploader.waiting == 0 }
        XCTAssertEqual(uploader.waiting, 0)
        XCTAssertEqual(sent, 1)
    }

    /// Each bundle that confirms nothing would go again at once, without an end.
    func testSoundThatIsNeverTakenPausesOnlyTheSound() async throws {
        try sound(3)
        let bad: [@Sendable (Data) -> (Int, Data)] = [{ FakeMac.store($0) { _ in "badHash" } }, { FakeMac.store($0) { _ in "notStored" } }, { _ in (503, Data()) }, { _ in (422, Data()) }, { _ in (200, Data("?".utf8)) }]
        for (place, one) in bad.enumerated() {
            Self.asked.value = []
            answer(sound: one)
            let uploader = try uploader()
            await until { sent > 0 && isIdle(uploader) }
            for _ in 0..<3 { uploader.send() }
            uploader.macAnswered() // it is no problem of the network
            uploader.send()
            _ = uploader.add(try made.pages(place * 100..<place * 100 + 100))
            uploader.send()
            await until { uploader.waiting == 0 }
            XCTAssertEqual(uploader.waiting, 0, "\(place)")
            XCTAssertFalse(uploader.isPausing, "\(place)")
            XCTAssertEqual(sent, 1, "\(place)")
        }
    }

    /// The one that the Mac never takes fills a whole bundle.
    func testOneRecordingThatTheMacCannotTakeDoesNotHoldBackTheOthers() async throws {
        let ids = [try sound(400), try sound(3)].sorted { $0.uuidString < $1.uuidString }, bad = ids[0], good = ids[1]
        for number in store.files(of: bad).count..<400 { try Data("more \(number)".utf8).write(to: store.folder.appendingPathComponent(String(format: "\(bad.uuidString)/%08d.part", number))) }
        let sounds = SoundUploads(folder: made.file("sound-bundles")), outbox = outbox()
        sounds.sources = ["glasses": SoundSource(outbox: outbox)]
        let first = try await sounds.next(), one = try XCTUnwrap(first)
        XCTAssertTrue(one.bundle.names.allSatisfy { $0.hasPrefix(bad.uuidString) })
        let settled = try await sounds.apply(PagesAnswer(pages: one.bundle.names.map { PageAnswer(name: $0, problem: "notStored") }), to: one.name)
        XCTAssertEqual(settled, 0)
        let second = try await sounds.next(), two = try XCTUnwrap(second)
        XCTAssertTrue(two.bundle.names.allSatisfy { $0.hasPrefix(good.uuidString) })
        _ = try await sounds.apply(try PhoneLink.decoder.decode(PagesAnswer.self, from: FakeMac.store(two.bundle.data).1), to: two.name)
        while let next = try await sounds.next() {
            if next.bundle.names[0].hasPrefix(bad.uuidString) { return } // its turn comes again
            _ = try await sounds.apply(try PhoneLink.decoder.decode(PagesAnswer.self, from: FakeMac.store(next.bundle.data).1), to: next.name)
        }
        XCTFail("it was forgotten")
    }

    /// iOS holds an upload from the background, and the person opens the app.
    func testHurryMakesOnlyTheSoundAgain() async throws {
        try sound(3)
        answer { _ in (0, Data()) }
        let uploader = try uploader()
        await until { sent == 1 }
        let held = try XCTUnwrap(uploader.sounds.open)
        uploader.hurry()
        XCTAssertEqual(uploader.sounds.open, held, "it is new, and made on the screen")
        uploader.sounds.found(held)
        XCTAssertTrue(uploader.sounds.isHeld)
        // Pages that go now must not start from the beginning.
        FakeMac.answer = { request, body in
            Self.asked.value.append(request.url!.path)
            return request.url!.path == "/v1/pages" ? (0, Data()) : FakeMac.store(body)
        }
        _ = uploader.add(try made.pages(0..<400))
        uploader.send()
        await until { Self.asked.value.contains("/v1/pages") }
        uploader.hurry()
        await until { isIdle(uploader) }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(Self.asked.value.count { $0 == "/v1/pages" }, 1)
        XCTAssertEqual(sent, 1, "the pages go first again")
        XCTAssertNil(uploader.sounds.pause.until)
        uploader.cancelAll()
    }

    /// Another address while a bundle is with iOS.
    func testAChangedLinkCancelsTheSoundToo() async throws {
        try sound(3)
        answer { _ in (0, Data()) }
        let uploader = try uploader()
        await until { sent == 1 }
        XCTAssertNotNil(uploader.sounds.open)
        answer { FakeMac.store($0) }
        hasInbox = false // nobody asked the new Mac yet
        uploader.startAgain(newKey: true)
        await until { isIdle(uploader) }
        XCTAssertNil(uploader.sounds.open)
        XCTAssertEqual(sent, 1)
        hasInbox = true
        uploader.send()
        await until { sent == 2 && isIdle(uploader) }
        XCTAssertEqual(sent, 2)
    }

    func testAWrongKeyStopsBoth() async throws {
        try sound(3)
        answer { _ in (401, Data()) }
        let uploader = try uploader()
        await until { uploader.wrongKey }
        XCTAssertTrue(uploader.wrongKey)
        uploader.send()
        XCTAssertEqual(sent, 1)
    }

    func testSoundIsNeverCountedAsAPage() async throws {
        try sound(3)
        answer { FakeMac.store($0) }
        let uploader = try uploader(), before = uploader.lastConfirmed
        uploader.pagesConfirmed = { XCTFail("no page was confirmed") }
        await until { sent == 1 && isIdle(uploader) }
        XCTAssertEqual(sent, 1)
        XCTAssertEqual(uploader.lastConfirmed, before)
        XCTAssertEqual(uploader.waiting, 0)
    }

    func testWhileThePagesPauseNoSoundGoes() async throws {
        try sound(3)
        answer(pages: 503) { FakeMac.store($0) }
        let uploader = try uploader(try made.pages(0..<30))
        await until { uploader.isPausing }
        uploader.send()
        await until { isIdle(uploader) }
        XCTAssertEqual(sent, 0)
    }

    /// Nothing else may wake the app again: the last thing before a suspension is one upload for later.
    func testDuringAPauseTheSystemGetsOneBundleForLater() async throws {
        try sound(3)
        answer { _ in (503, Data()) }
        let uploader = try uploader()
        await until { sent == 1 && isIdle(uploader) }
        uploader.send()
        XCTAssertNil(uploader.sounds.work)
        uploader.send(isLeaving: true)
        await uploader.sounds.settled()
        XCTAssertNotNil(uploader.sounds.open)
        XCTAssertEqual(uploader.sounds.isLeaving, false)
        uploader.cancelAll()
        await until { isIdle(uploader) }
        XCTAssertNil(uploader.sounds.open)
    }

    /// iOS suspends the app as soon as it is told.
    func testIOSIsToldOnlyAfterTheNextSoundIsWithIt() async throws {
        try sound(500)
        answer { FakeMac.store($0) }
        let uploader = try uploader()
        var told: Bool?
        uploader.eventsHandled = { told = uploader.sounds.work == nil }
        await until { sent == 1 }
        uploader.urlSessionDidFinishEvents(forBackgroundURLSession: .shared)
        await until { told != nil }
        XCTAssertEqual(told, true)
        XCTAssertFalse(uploader.sounds.isLeaving)
        await until { sent == 2 && isIdle(uploader) }
        XCTAssertEqual(sent, 2)
    }

    func testAnUploadOfTheRunBeforeIsNotSentAgainAndItsAnswerCounts() async throws {
        let id = try sound(2), outbox = outbox(), sounds = SoundUploads(folder: made.file("sound-bundles"))
        sounds.sources = ["glasses": SoundSource(outbox: outbox)]
        let made = try await sounds.next(), next = try XCTUnwrap(made)
        XCTAssertTrue(next.name.hasPrefix("sounds glasses "))
        XCTAssertEqual(next.name.split(separator: " ").count, 3)

        let later = SoundUploads(folder: self.made.file("sound-bundles"))
        later.sources = ["glasses": SoundSource(outbox: outbox)]
        later.found(next.name)
        later.removeOthers()
        XCTAssertEqual(later.open, next.name)
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(later.file(next.name)).path), "iOS still reads it")
        XCTAssertTrue(later.isHeld)
        let answer = try PhoneLink.decoder.decode(PagesAnswer.self, from: FakeMac.store(next.bundle.data).1)
        let settled = try await later.apply(answer, to: next.name), unknown = try await later.apply(answer, to: "sounds other 1")
        XCTAssertEqual(settled, 2)
        XCTAssertEqual(unknown, 0)
        later.ended(next.name)
        later.removeOthers()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: self.made.file("sound-bundles").path), [])
        let progress = try await outbox.progress(of: id)
        XCTAssertEqual(progress.waiting, 0)
    }
}
