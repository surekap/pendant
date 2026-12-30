import AVFAudio
import Domain
import PendantKit
import XCTest
@testable import Pendant

/// A made-up engine: it hears one word in each page.
actor MadeUpEngine: QuickEngine {
    var answer = QuickLanguage.ready("mul-IN"), isBroken = false, isSlow = false
    private(set) var calls: [Int] = [], downloads: [String] = [], isWorking = false
    func set(_ answer: QuickLanguage) { self.answer = answer }
    func set(broken: Bool) { isBroken = broken }
    func set(slow: Bool) { isSlow = slow }
    func language() -> QuickLanguage { answer }
    func download(_ language: String) { downloads.append(language); answer = .ready(language) }
    func pieces(in file: URL, language: String) async throws -> [LivePiece] {
        let pages = Int((Double(try AVAudioFile(forReading: file).length) / 24_000).rounded())
        calls.append(pages)
        if isBroken { throw CocoaError(.featureUnsupported) }
        isWorking = true
        defer { isWorking = false }
        while isSlow { try await Task.sleep(for: .milliseconds(10)) }
        let words = (0..<pages).map { LiveWord(text: " secret", start: Double($0) * 1.5, end: Double($0) * 1.5 + 1.4, confidence: 0.9) }
        return [LivePiece(recognizer: LiveRecognizer(locale: language, languages: ["en"]), words: words, end: Double(pages) * 1.5, isFinal: true)]
    }
}

@MainActor
final class QuickTextMakerTests: XCTestCase {
    private var made: MadeUpPages!
    private let engine = MadeUpEngine()
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private var log: [String] = [], isSaving = false
    private var settings: UserDefaults!
    override func setUp() async throws {
        made = try MadeUpPages()
        let name = "quick-\(UUID().uuidString)"
        settings = UserDefaults(suiteName: name)
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: name) }
        for index in 0..<300 { _ = try made.page(index, data: MadeUpPage.data(at: start.addingTimeInterval(Double(index) * 1.5)), at: 0) }
    }

    private func until(_ what: () async -> Bool) async { for _ in 0..<500 where !(await what()) { try? await Task.sleep(for: .milliseconds(10)) } }
    private func job(_ pages: Range<Int>) -> QuickJob {
        let all = pages.map { PendantPageIdentity(deviceID: "test-pendant-id", sessionID: "1", runID: "2", sequence: $0, pageIndex: $0) }
        return QuickJob(pages: all, end: start.addingTimeInterval(Double(pages.upperBound) * 1.5))
    }
    private func maker(isOn: Bool? = true) async -> QuickTextMaker {
        let maker = QuickTextMaker(engine: engine, settings: settings, partPages: 40, sound: made.file("quick-sound"), isSaving: { [weak self] in self?.isSaving ?? false })
        maker.note = { [weak self] in self?.log.append($0) }
        if let isOn { settings.set(isOn, forKey: QuickTextMaker.key) }
        maker.open(folder: made.file("quick-texts"))
        maker.use(made.ledger)
        maker.activeChanged(true)
        await until { maker.language != nil }
        return maker
    }
    private func words(_ maker: QuickTextMaker, _ job: QuickJob) -> Int { maker.texts.filter { $0.id == job.id }.flatMap(\.lines).reduce(0) { $0 + $1.text.split(separator: " ").count } }
    private var later: Date { start.addingTimeInterval(10_000) }

    func testTheNewestIsMadeInPartsAndEachWordIsThereOneTime() async throws {
        let maker = await maker(), one = job(0..<100)
        maker.look(newest: one, isCopying: false, now: later)
        await until { maker.working == nil && !maker.texts.isEmpty }
        XCTAssertEqual(words(maker, one), 100)
        let lines = maker.texts[0].lines
        XCTAssertEqual(lines.map(\.start), lines.map(\.start).sorted())
        let calls = await engine.calls
        XCTAssertGreaterThan(calls.count, 2)
        XCTAssertEqual(QuickTextFiles(folder: made.file("quick-texts")).load(), maker.texts)
        XCTAssertFalse(FileManager.default.fileExists(atPath: made.file("quick-sound").path), "the sound is removed")
        maker.look(newest: one, isCopying: false, now: later)
        XCTAssertNil(maker.working)
    }

    func testAGrowingRecordingGetsOnlyTheNewPart() async throws {
        let maker = await maker(), one = job(0..<60), more = job(0..<65), most = job(0..<90)
        maker.look(newest: one, isCopying: false, now: later)
        await until { words(maker, one) == 60 && maker.working == nil }
        maker.look(newest: more, isCopying: false, now: more.end)
        XCTAssertNil(maker.working, "a small part waits")
        maker.look(newest: most, isCopying: false, now: most.end)
        await until { words(maker, one) == 90 && maker.working == nil }
        XCTAssertEqual(words(maker, one), 90)
        let last = await engine.calls.last
        XCTAssertLessThanOrEqual(last ?? 99, 50)
    }

    func testATapGoesFirstAndTheAutomaticOneGoesOnLater() async throws {
        let maker = await maker(), newest = job(200..<260), old = job(0..<60)
        await engine.set(slow: true)
        maker.look(newest: newest, isCopying: false, now: later)
        await until { await engine.isWorking }
        maker.make(old)
        await until { maker.working?.id == old.id }
        XCTAssertEqual(maker.working?.id, old.id)
        await engine.set(slow: false)
        await until { words(maker, old) == 60 }
        await until { words(maker, newest) == 60 }
        XCTAssertEqual(words(maker, old), 60)
        XCTAssertEqual(words(maker, newest), 60)
    }

    func testAwayAndBackGoesOnWithoutAWordTwoTimes() async throws {
        let maker = await maker(), one = job(0..<100)
        maker.make(one)
        await until { !maker.texts.isEmpty }
        await engine.set(slow: true)
        maker.activeChanged(false)
        await until { maker.working == nil }
        let there = words(maker, one)
        XCTAssertGreaterThan(there, 0)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(maker.working, "nothing runs in the background")
        await engine.set(slow: false)
        maker.activeChanged(true)
        await until { words(maker, one) == 100 }
        XCTAssertEqual(words(maker, one), 100)
    }

    func testADraftOverASetBackCoversAllOfItsSound() async throws {
        for index in 300..<310 { _ = try made.page(index, data: MadeUpPage.data(at: start.addingTimeInterval(430 + Double(index - 300) * 1.5)), at: 0) }
        let maker = await maker(), one = job(200..<310)
        maker.make(one)
        await until { maker.working == nil && !maker.texts.isEmpty }
        XCTAssertEqual(words(maker, one), 110)
        XCTAssertEqual(maker.texts.first?.span, DateInterval(start: start.addingTimeInterval(300), end: start.addingTimeInterval(450)))
    }

    func testStopStays() async throws {
        let maker = await maker(), one = job(0..<60)
        await engine.set(slow: true)
        maker.look(newest: one, isCopying: false, now: later)
        await until { await engine.isWorking }
        maker.stop()
        await until { maker.working == nil }
        maker.look(newest: one, isCopying: false, now: later)
        XCTAssertNil(maker.working)
        await engine.set(slow: false)
        maker.make(one)
        await until { words(maker, one) == 60 }
        XCTAssertEqual(words(maker, one), 60)
    }

    func testNothingRunsAutomaticallyWhenItIsOffOrMustWait() async throws {
        for (isOn, saves, copies) in [(nil, false, false), (false, false, false), (true, true, false), (true, false, true)] as [(Bool?, Bool, Bool)] {
            settings.removeObject(forKey: QuickTextMaker.key)
            isSaving = saves
            let maker = await maker(isOn: isOn)
            maker.look(newest: job(0..<40), isCopying: copies, now: later)
            XCTAssertNil(maker.working)
        }
        let calls = await engine.calls
        XCTAssertEqual(calls, [])
        let maker = await maker()
        isSaving = true
        maker.make(job(0..<40)) // a tap works in Low Power Mode
        await until { !maker.texts.isEmpty }
        XCTAssertEqual(maker.texts.count, 1)
    }

    func testAnEngineThatFailsIsNotAskedForEver() async throws {
        let maker = await maker(), one = job(0..<40)
        await engine.set(broken: true)
        for _ in 0..<5 {
            maker.look(newest: one, isCopying: false, now: later)
            await until { maker.working == nil }
        }
        let calls = await engine.calls
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(maker.problems[one.id], "The draft could not be made.")
        await engine.set(broken: false)
        maker.make(one)
        await until { !maker.texts.isEmpty }
        XCTAssertNil(maker.problems[one.id])
    }

    func testNothingDownloadsWithoutATap() async throws {
        await engine.set(.needsDownload("mul-IN"))
        let maker = await maker()
        maker.look(newest: job(0..<40), isCopying: false, now: later)
        maker.make(job(0..<40))
        try await Task.sleep(for: .milliseconds(50))
        var downloads = await engine.downloads
        XCTAssertEqual(downloads, [])
        XCTAssertNil(maker.working)
        await maker.turnOn()
        downloads = await engine.downloads
        XCTAssertEqual(downloads, ["mul-IN"])
        XCTAssertEqual(maker.isOn, true)
        XCTAssertEqual(maker.language, .ready("mul-IN"))
    }

    func testAnIPhoneWithoutALanguageMakesNothing() async throws {
        await engine.set(.none)
        let maker = await maker()
        maker.make(job(0..<40))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(maker.working)
        XCTAssertFalse(maker.canMake)
    }

    func testTheLogHasNoDraftText() async throws {
        let maker = await maker()
        maker.make(job(0..<40))
        await until { maker.working == nil && !log.isEmpty }
        XCTAssertFalse(log.isEmpty)
        XCTAssertFalse(log.joined().contains("secret"))
    }

    func testADeletedRecordingStopsItsDraft() async throws {
        let maker = await maker(), one = job(0..<100)
        maker.make(one)
        await until { !maker.texts.isEmpty }
        maker.remove(DateInterval(start: start, end: start.addingTimeInterval(200)))
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(maker.texts, [])
        XCTAssertNil(maker.working)
        XCTAssertEqual(QuickTextFiles(folder: made.file("quick-texts")).load(), [])
    }

    // MARK: The live text

    private func live(_ from: Double, _ to: Double, first: Int = 0, last: Int = 10) -> QuickText {
        let pages = [first, last].map { PendantPageIdentity(deviceID: "test-pendant-id", sessionID: "1", runID: "2", sequence: $0, pageIndex: $0) }
        return QuickText(id: QuickText.liveMark + "a", pages: pages, start: start.addingTimeInterval(from), through: start.addingTimeInterval(to), language: "live", madeAt: start,
                         lines: [.init(id: UUID(), start: start.addingTimeInterval(from), end: start.addingTimeInterval(to), text: "heard live")])
    }

    func testADraftStopsForTheLiveTextAndGoesOnAfterIt() async {
        let maker = await maker()
        var isLive = false
        maker.isHeld = { isLive }
        await engine.set(slow: true)
        maker.make(job(0..<40))
        await until { await engine.isWorking }
        isLive = true
        maker.holdChanged()
        await until { maker.working == nil }
        XCTAssertNil(maker.working)
        await engine.set(slow: false)
        maker.look(newest: job(40..<80), isCopying: false, now: later)
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(maker.working, "nothing starts during the live text")
        XCTAssertEqual(maker.texts, [])
        isLive = false
        maker.holdChanged()
        await until { maker.isDone(job(0..<40)) }
        XCTAssertTrue(maker.isDone(job(0..<40)))
    }

    func testTheLiveTextStaysUntilTheDraftOfTheRecording() async {
        let maker = await maker()
        let text = live(3, 15)
        maker.keep(live: text)
        let span = DateInterval(start: start, end: start.addingTimeInterval(60))
        XCTAssertEqual(QuickRules.lines(in: span, of: maker.texts).map(\.text), ["heard live"])
        XCTAssertFalse(QuickRules.isCovered(text.span, by: maker.texts), "a live text can have holes, so the draft is still made")
        XCTAssertEqual(QuickTextFiles(folder: made.file("quick-texts")).load(), [text], "also after a new start of the app")
        maker.make(job(0..<40))
        await until { maker.isDone(job(0..<40)) }
        XCTAssertFalse(maker.texts.contains(where: \.isLive))
        XCTAssertFalse(QuickRules.lines(in: span, of: maker.texts).contains { $0.text == "heard live" })
    }

    func testTheLiveTextNeedsNoDrafts() async {
        let maker = await maker(isOn: false)
        maker.keep(live: live(3, 15))
        XCTAssertEqual(maker.texts.count, 1)
        maker.keep(live: { var one = live(3, 15); one.lines = []; return one }())
        XCTAssertEqual(maker.texts, [], "the person deleted the recording")
    }

    func testTheLanguageFileAloneTurnsNoDraftsOn() async {
        await engine.set(.needsDownload("mul-IN"))
        let maker = await maker(isOn: nil)
        await maker.download()
        let downloads = await engine.downloads
        XCTAssertEqual(downloads, ["mul-IN"])
        XCTAssertEqual(maker.language, .ready("mul-IN"))
        XCTAssertNil(maker.isOn)
    }

    func testTheLiveTextWaitsUntilTheEngineIsFree() async throws {
        let turns = TurnEngine(engine)
        await engine.set(slow: true)
        let sound = made.file("sound.wav")
        try AVAudioFile(forWriting: sound, settings: AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!.settings).write(from: { let one = AVAudioPCMBuffer(pcmFormat: AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!, frameCapacity: 24_000)!; one.frameLength = 24_000; return one }())
        let draft = Task { try await turns.pieces(in: sound, language: "mul-IN") }
        await until { await engine.isWorking }
        draft.cancel()
        await turns.idle()
        let isWorking = await engine.isWorking
        XCTAssertFalse(isWorking)
    }
}
