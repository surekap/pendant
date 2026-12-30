import AVFAudio
import Domain
import Foundation
import XCTest
@testable import Pendant
@testable import PendantKit

/// Hears one word in each second: "s0", "s1" and so on, counted in the file.
private actor SecondsEngine: QuickEngine {
    var answer = QuickLanguage.ready("mul-IN"), isSlow = false, isBroken = false, hearsNothing = false
    private(set) var calls: [Int] = [], isWorking = false, atTheSameTime = 0, mostAtTheSameTime = 0
    func set(_ answer: QuickLanguage) { self.answer = answer }
    func set(slow: Bool) { isSlow = slow }
    func set(broken: Bool) { isBroken = broken }
    func setHearsNothing() { hearsNothing = true }
    func language() -> QuickLanguage { answer }
    func download(_ language: String) { answer = .ready(language) }
    func pieces(in file: URL, language: String) async throws -> [LivePiece] {
        let seconds = Int((Double(try AVAudioFile(forReading: file).length) / 16_000).rounded())
        calls.append(seconds)
        if isBroken { throw CocoaError(.featureUnsupported) }
        (isWorking, atTheSameTime) = (true, atTheSameTime + 1)
        mostAtTheSameTime = max(mostAtTheSameTime, atTheSameTime)
        defer { (isWorking, atTheSameTime) = (false, atTheSameTime - 1) }
        repeat { try await Task.sleep(for: .milliseconds(10)) } while isSlow
        if hearsNothing { return [] }
        let words = (0..<seconds).map { LiveWord(text: " secret", start: Double($0) + 0.05, end: Double($0) + 0.95, confidence: 0.9) }
        return [LivePiece(recognizer: LiveRecognizer(locale: language, languages: ["en"]), words: words, end: Double(seconds), isFinal: true)]
    }
}

private final class Heard: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var seconds: Double { lock.withLock { Double(count) / 16_000 } }
    func add(_ more: Int) { lock.withLock { count += more } }
}

private struct FalseFinder: SpeechFinder {
    let speech: TimeInterval
    let heard: Heard
    func add(_ samples: [Float]) {
        heard.add(samples.count)
        Thread.sleep(forTimeInterval: 0.02)
    }
    func finish() -> TimeInterval { speech }
}

@MainActor
final class ClipTextsTests: XCTestCase {
    private let home = FileManager.default.temporaryDirectory.appendingPathComponent("clips-\(UUID().uuidString)", isDirectory: true)
    private lazy var store = SoundPartStore(folder: home.appendingPathComponent("parts"))
    private lazy var texts = home.appendingPathComponent("texts")
    private let engine = SecondsEngine()
    private var quick: QuickTextMaker!
    private var log: [String] = [], isSaving = false, isRecording = false
    private final class Finder: @unchecked Sendable { var speech: TimeInterval? = 5 }
    private let finder = Finder(), heard = Heard()
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() async throws { await makeQuick(isOn: true) }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: home) }

    private func until(_ what: () async -> Bool) async { for _ in 0..<500 where !(await what()) { try? await Task.sleep(for: .milliseconds(10)) } }

    private func makeQuick(isOn: Bool?) async {
        let name = "clips-\(UUID().uuidString)", settings = UserDefaults(suiteName: name)!
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: name) }
        if let isOn { settings.set(isOn, forKey: QuickTextMaker.key) }
        quick = QuickTextMaker(engine: engine, settings: settings, sound: home.appendingPathComponent("quick-sound"), isSaving: { [weak self] in self?.isSaving ?? false })
        quick.open(folder: home.appendingPathComponent("quick-texts"))
        quick.activeChanged(true)
        await until { quick.language != nil }
    }

    private func make() -> ClipTexts {
        let clips = ClipTexts(quick: quick, engine: engine, folder: texts, sound: home.appendingPathComponent("sound"), filesAtATime: 4) { [finder, heard] in
            guard let speech = finder.speech else { throw CocoaError(.featureUnsupported) }
            return FalseFinder(speech: speech, heard: heard)
        }
        clips.note = { [weak self] in self?.log.append($0) }
        clips.isRecording = { [weak self] in self?.isRecording ?? false }
        clips.activeChanged(true)
        return clips
    }

    /// `pauseAt`: 60 seconds without the glasses after so many seconds.
    @discardableResult private func record(_ seconds: Int, at offset: TimeInterval = 0, level: Float = 0.3, pauseAt: Int? = nil) throws -> UUID {
        let id = UUID(), clock = UUID(), store = store
        let writer = try SoundPartWriter(recording: id) { try store.save($0) }
        func time(_ second: Int) -> SoundTime {
            let more = offset + Double(second) + (pauseAt.map { second >= $0 ? 60 : 0 } ?? 0)
            return SoundTime(wall: start.addingTimeInterval(more), uptime: more, clockID: clock)
        }
        for second in 0..<seconds {
            if second == pauseAt { try writer.pause(.notConnected) }
            try writer.add(SoundBuffer(samples: (0..<16_000).map { level * sin(Float($0) / 5) }, start: time(second), inputRate: 16_000, latency: 0))
        }
        try writer.end(.person, at: time(seconds))
        return id
    }
    private func give(_ clips: ClipTexts) { clips.take(store.recordings(), in: store) }
    private func words(_ clips: ClipTexts, _ id: UUID) -> Int { clips.lines(of: id).reduce(0) { $0 + $1.text.split(separator: " ").count } }
    private func bytes(_ folder: URL) -> [String: Data] {
        var all: [String: Data] = [:]
        for case let file as URL in FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)! { if let data = try? Data(contentsOf: file) { all[file.path] = data } }
        return all
    }

    // MARK: The check

    func testRecordingsThatAreAlreadyThereAreCheckedAndTheResultIsKept() async throws {
        await makeQuick(isOn: false)
        let one = try record(3), clips = make(), before = bytes(store.folder)
        XCTAssertNil(clips.check(of: one))
        give(clips)
        await until { clips.check(of: one) != nil }
        XCTAssertEqual(clips.check(of: one)?.result, .speech)
        XCTAssertEqual(bytes(store.folder), before, "the parts are only read")
        XCTAssertEqual(log.count, 1)
        XCTAssertNotNil(log.first?.wholeMatch(of: /glasses: checked seconds=3 peak-db=-(9|10|11) average-db=-13 loudest-db=-13 silent-seconds=0 zero-percent=[0-9]+ low-db=-13 high-db=-[0-9]+ speech-seconds=5/), "\(log)")
        finder.speech = 0
        let later = make()
        give(later)
        XCTAssertEqual(later.check(of: one)?.result, .speech, "from the file")
    }

    func testTheWordsOfTheCheck() {
        func text(_ level: Float, _ speech: TimeInterval?, hasText: Bool = false) -> String {
            var meter = SoundMeter()
            meter.add((0..<32_000).map { level * sin(Float($0) / 5) })
            return ClipTexts.text(SoundCheck(meter, speech: speech), hasText: hasText)
        }
        XCTAssertEqual(text(0.3, 2), "Speech heard")
        XCTAssertEqual(text(0.3, 0), "Sound, but no speech found")
        XCTAssertEqual(text(0.3, 0, hasText: true), "Speech heard", "a draft has words")
        XCTAssertEqual(text(0.3, nil), "Sound, not checked for speech")
        XCTAssertEqual(text(0.002, 0), "Very quiet")
        XCTAssertEqual(text(0.002, 2), "Speech heard, but very quiet")
        XCTAssertEqual(text(0, 0), "No sound")
        XCTAssertEqual(ClipTexts.text(nil, hasText: false), "Checking the sound")
    }

    func testTheNumbersOfTheCheck() {
        func detail(_ level: Float, _ speech: TimeInterval?) -> String? {
            var meter = SoundMeter()
            meter.add((0..<32_000).map { level * sin(Float($0) / 5) } + [Float](repeating: 0, count: level > 0.1 ? 16_000 : 0))
            return ClipTexts.detail(SoundCheck(meter, speech: speech))
        }
        XCTAssertEqual(detail(0.3, 2), "Speech in about 2 of 3 seconds. Silence in about 1 of 3 seconds.")
        XCTAssertEqual(detail(0.3, nil), "Silence in about 1 of 3 seconds.")
        XCTAssertEqual(detail(0.3, 1), "Silence in about 1 of 3 seconds.", "one second is no speech, and the text above says so")
        XCTAssertNil(detail(0.002, 0))
        XCTAssertEqual(detail(0, 0), "Almost nothing can be heard in this recording. The glasses sent no voice.")
    }

    /// The app is open for a moment at a time.
    func testTheCheckOfALongRecordingGoesOnWhereItStopped() async throws {
        await makeQuick(isOn: false)
        let one = try record(63), first = make()
        give(first)
        await until { heard.seconds > 25 } // the first step has 20 seconds
        first.activeChanged(false)
        await until { first.working == nil }
        XCTAssertNil(first.check(of: one))
        let before = heard.seconds, second = make()
        give(second)
        await until { second.check(of: one) != nil }
        XCTAssertEqual(try XCTUnwrap(second.check(of: one)).seconds, 63, accuracy: 0.1)
        XCTAssertLessThan(heard.seconds - before, 45, "not from the beginning")
    }

    /// One quiet line in the list: the result when nobody spoke, or else what happens with the draft.
    func testTheLineOfTheList() {
        func line(_ level: Float, _ speech: TimeInterval, _ status: ClipStatus) -> String? {
            var meter = SoundMeter()
            meter.add((0..<64_000).map { level * sin(Float($0) / 6) })
            return ClipTexts.line(SoundCheck(meter, speech: speech), status)
        }
        XCTAssertEqual(ClipTexts.line(nil, .waits), "Checking the sound")
        XCTAssertEqual(line(0, 0, .noText), "No sound")
        XCTAssertEqual(line(0.3, 0, .waits), "Sound, but no speech found")
        XCTAssertEqual(line(0.3, 4, .waits), "The draft comes soon")
        XCTAssertEqual(line(0.3, 4, .off), "No text: drafts are off")
        XCTAssertEqual(line(0.3, 4, .noText), "Speech heard")
        // The person asked for a draft of a quiet clip.
        XCTAssertEqual(line(0, 0, .making(0.5)), "Making the draft… 50%")
        XCTAssertEqual(line(0, 0, .problem("It did not work")), "It did not work")
    }

    /// Nil: the row shows the draft.
    func testWhatIsMoreImportantThanTheDraft() {
        func meter(_ sample: (Int) -> Float) -> SoundMeter {
            var meter = SoundMeter()
            meter.add((0..<64_000).map(sample))
            return meter
        }
        let speech = SoundCheck(meter { 0.3 * sin(Float($0) / 6) }, speech: 4), clicks = SoundCheck(meter { $0 % 8_000 < 48 ? 0.05 : 0 }, speech: 1)
        XCTAssertNil(ClipTexts.line(speech, .done, hasText: true, damaged: 0, isPreparing: false))
        XCTAssertEqual(ClipTexts.line(clicks, .done, hasText: true, damaged: 0, isPreparing: false), "Mostly clicks, some words found")
        XCTAssertEqual(ClipTexts.line(speech, .done, hasText: true, damaged: 2, isPreparing: false), "Parts that cannot be read: 2")
        XCTAssertEqual(ClipTexts.line(speech, .done, hasText: true, damaged: 2, isPreparing: true), "Preparing the sound…")
        XCTAssertEqual(ClipTexts.line(speech, .waits, hasText: false, damaged: 0, isPreparing: false), "The draft comes soon")
    }

    func testClicksAreNoSpeechAlsoWithWordsOfTheEngine() {
        var meter = SoundMeter()
        meter.add((0..<64_000).map { $0 % 8_000 < 48 ? 0.05 : 0 })
        let check = SoundCheck(meter, speech: 1)
        XCTAssertEqual(ClipTexts.text(check, hasText: false), "Only clicks, no speech found")
        XCTAssertEqual(ClipTexts.text(check, hasText: true), "Mostly clicks, some words found")
        XCTAssertEqual(ClipTexts.detail(check), "Almost nothing can be heard in this recording. The glasses sent no voice.")
    }

    /// The classifier can fail. The levels are shown, and the next opening of the app tries again.
    func testAClassifierThatFailsIsAskedAgainLater() async throws {
        finder.speech = nil
        let one = try record(3), clips = make()
        give(clips)
        await until { clips.check(of: one) != nil && clips.working == nil }
        XCTAssertEqual(clips.check(of: one)?.result, .unknown)
        finder.speech = 5
        clips.activeChanged(false)
        clips.activeChanged(true)
        await until { clips.check(of: one)?.result == .speech }
        XCTAssertEqual(clips.check(of: one)?.result, .speech)
    }

    // MARK: The draft

    func testEachRecordingGetsADraftTheNewestFirst() async throws {
        let old = try record(3), new = try record(7, at: 1_000), clips = make()
        give(clips)
        await until { clips.status(of: old) == .done && clips.status(of: new) == .done }
        XCTAssertEqual([words(clips, old), words(clips, new)], [3, 7])
        let calls = await engine.calls
        XCTAssertEqual(calls, [7, 3])
        XCTAssertEqual(clips.lines(of: new).first?.start.timeIntervalSince(start) ?? 0, 1_000.05, accuracy: 0.01)
        XCTAssertFalse(log.contains { $0.contains("secret") }, "no text in the log")
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent("sound").path), "the copy of the sound is removed")
        let later = make()
        give(later)
        XCTAssertEqual(later.lines(of: new), clips.lines(of: new))
        XCTAssertEqual(later.status(of: new), .done)
    }

    /// 20 seconds are one step here.
    func testALongRecordingIsMadeInStepsAndEachWordIsThereOneTime() async throws {
        let one = try record(63), clips = make()
        give(clips)
        await until { clips.status(of: one) == .done }
        XCTAssertEqual(words(clips, one), 63)
        let calls = await engine.calls
        XCTAssertGreaterThan(calls.count, 3)
        let starts = clips.lines(of: one).map(\.start)
        XCTAssertEqual(starts, starts.sorted())
    }

    func testAPauseEndsALineAndTheClockIsRightAfterIt() async throws {
        let one = try record(12, pauseAt: 7), clips = make()
        give(clips)
        await until { clips.status(of: one) == .done }
        let lines = clips.lines(of: one)
        XCTAssertEqual(lines.count, 2)
        XCTAssertEqual(lines.last?.start.timeIntervalSince(start) ?? 0, 67.05, accuracy: 0.01)
        let anchors = store.anchors(of: one)
        XCTAssertEqual(QuickSound.place(of: try XCTUnwrap(lines.last), in: anchors), 7.05, accuracy: 0.01, "the place in the sound")
    }

    func testADamagedPartIsLeftOut() async throws {
        let one = try record(12), file = store.files(of: one)[1]
        try Data("x".utf8).write(to: file)
        let clips = make()
        give(clips)
        await until { clips.status(of: one) == .done }
        XCTAssertEqual(words(clips, one), 7)
    }

    func testNoSoundDoesNotAskTheEngine() async throws {
        let one = try record(3, level: 0), clips = make()
        give(clips)
        await until { clips.status(of: one) == .noText }
        XCTAssertEqual(clips.status(of: one), .noText)
        let calls = await engine.calls
        XCTAssertEqual(calls, [])
    }

    /// The check can be wrong, so the person can ask for a draft.
    func testATapMakesADraftAlsoWithoutSound() async throws {
        let one = try record(3, level: 0), clips = make()
        give(clips)
        await until { clips.status(of: one) == .noText && clips.working == nil }
        clips.make(one)
        await until { clips.status(of: one) == .done }
        XCTAssertEqual(words(clips, one), 3)
    }

    func testNoSoundPromisesNoDraft() async throws {
        await makeQuick(isOn: false)
        let one = try record(3, level: 0), clips = make()
        give(clips)
        await until { clips.check(of: one) != nil }
        XCTAssertEqual(clips.status(of: one), .noText, "not that drafts are off")
    }

    /// Pendant recordings get their drafts by the clock. A glasses recording of the same time must stay out.
    func testTheTextIsNotInTheDraftsOfThePendant() async throws {
        let one = try record(7), clips = make()
        give(clips)
        await until { clips.status(of: one) == .done }
        XCTAssertEqual(quick.texts, [])
    }

    // MARK: Why there is no text

    func testDraftsAreOffAndThenOn() async throws {
        await makeQuick(isOn: nil)
        await engine.set(.needsDownload("mul-IN"))
        quick.activeChanged(true)
        await until { quick.language?.mustDownload == true }
        let one = try record(3), clips = make()
        give(clips)
        await until { clips.check(of: one) != nil }
        XCTAssertEqual(clips.status(of: one), .off)
        quick.turnOff()
        XCTAssertEqual(clips.status(of: one), .off)
        await quick.turnOn()
        await until { clips.status(of: one) == .done }
        XCTAssertEqual(words(clips, one), 3, "it begins by itself after the download")
    }

    func testTheLanguageFileIsMissing() async throws {
        await engine.set(.needsDownload("mul-IN"))
        await makeQuick(isOn: true)
        let one = try record(3), clips = make()
        give(clips)
        await until { clips.check(of: one) != nil }
        XCTAssertEqual(clips.status(of: one), .needsFile)
        let calls = await engine.calls
        XCTAssertEqual(calls, [])
    }

    func testAnIPhoneWithoutAnEngine() async throws {
        await engine.set(.none)
        await makeQuick(isOn: true)
        let one = try record(3), clips = make()
        give(clips)
        XCTAssertEqual(clips.status(of: one), .cannot)
    }

    func testAProblemIsSaidAndATapTriesAgain() async throws {
        await engine.set(broken: true)
        let one = try record(3), clips = make()
        give(clips)
        await until { clips.status(of: one) == .problem("The draft could not be made.") }
        XCTAssertEqual(clips.status(of: one), .problem("The draft could not be made."))
        let calls = await engine.calls
        XCTAssertEqual(calls.count, 1, "not again and again")
        await engine.set(broken: false)
        clips.make(one)
        await until { clips.status(of: one) == .done }
        XCTAssertEqual(words(clips, one), 3)
    }

    func testInLowPowerModeOnlyATapMakesIt() async throws {
        isSaving = true
        let one = try record(3), clips = make()
        give(clips)
        await until { clips.check(of: one) != nil && clips.working == nil }
        XCTAssertEqual(clips.status(of: one), .lowPower)
        clips.make(one)
        await until { clips.status(of: one) == .done }
        XCTAssertEqual(words(clips, one), 3)
    }

    func testStopAndGoOn() async throws {
        await engine.set(slow: true)
        let one = try record(3), clips = make()
        give(clips)
        await until { await engine.isWorking }
        clips.stop()
        await until { clips.working == nil }
        XCTAssertEqual(clips.status(of: one), .stopped)
        await engine.set(slow: false)
        clips.make(one)
        await until { clips.status(of: one) == .done }
        XCTAssertEqual(words(clips, one), 3)
    }

    func testTurningOffEndsTheWork() async throws {
        await engine.set(slow: true)
        let one = try record(3), clips = make()
        give(clips)
        await until { await engine.isWorking }
        quick.turnOff()
        await until { clips.working == nil }
        XCTAssertNil(clips.working)
        XCTAssertEqual(clips.status(of: one), .off)
    }

    // MARK: Other things happen

    func testADeletedRecordingLeavesNothing() async throws {
        let one = try record(3), clips = make()
        give(clips)
        await until { clips.status(of: one) == .done }
        XCTAssertEqual(bytes(texts).count, 1)
        try store.delete(one)
        give(clips)
        XCTAssertEqual(clips.lines(of: one), [])
        XCTAssertEqual(bytes(texts).count, 0)
    }

    func testDeletingDuringTheWorkLeavesNothing() async throws {
        await engine.set(slow: true)
        let one = try record(3), clips = make()
        give(clips)
        await until { await engine.isWorking }
        try store.delete(one)
        give(clips)
        await engine.set(slow: false)
        await until { clips.working == nil }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(clips.lines(of: one), [])
        XCTAssertEqual(bytes(texts).count, 0)
    }

    func testTheTextOfADeletedRecordingGoesAtTheNextStart() async throws {
        let one = try record(3), clips = make()
        give(clips)
        await until { clips.status(of: one) == .done }
        try store.delete(one)
        give(make())
        XCTAssertEqual(bytes(texts).count, 0)
    }

    func testARecordingStopsTheWorkAndItGoesOnLater() async throws {
        await engine.set(slow: true)
        let one = try record(3), clips = make()
        give(clips)
        await until { await engine.isWorking }
        isRecording = true
        clips.lookAgain()
        await until { clips.working == nil }
        XCTAssertNil(clips.working)
        await engine.set(slow: false)
        isRecording = false
        clips.lookAgain()
        await until { clips.status(of: one) == .done }
        XCTAssertEqual(words(clips, one), 3)
    }

    func testTheAppGoesAwayAndComesBack() async throws {
        let one = try record(63), clips = make()
        give(clips)
        await until { !clips.lines(of: one).isEmpty }
        await engine.set(slow: true)
        clips.activeChanged(false)
        await until { clips.working == nil }
        XCTAssertNil(clips.working)
        await engine.set(slow: false)
        clips.activeChanged(true)
        await until { clips.status(of: one) == .done }
        XCTAssertEqual(words(clips, one), 63)
    }

    // MARK: The engine and the way out

    func testTwoDraftsTakeTurnsWithTheEngine() async throws {
        let one = try record(3), turns = TurnEngine(engine), file = home.appendingPathComponent("a.wav")
        try SoundPartStore.write(store.parts(of: one), to: file)
        await engine.set(slow: true)
        let first = Task { try await turns.pieces(in: file, language: "a") }
        await until { await engine.isWorking }
        let second = Task { try await turns.pieces(in: file, language: "b") }, third = Task { try await turns.pieces(in: file, language: "c") }
        try await Task.sleep(for: .milliseconds(50))
        third.cancel()
        first.cancel() // it does not block the others
        await engine.set(slow: false)
        let heard = try await second.value
        XCTAssertEqual(heard.first?.words.count, 3)
        let most = await engine.mostAtTheSameTime, calls = await engine.calls
        XCTAssertEqual(most, 1)
        XCTAssertEqual(calls.count, 2, "the cancelled one never began")
    }

    /// The Mac gets these recordings too.
    func testTheMarkOfADraft() throws {
        let line = QuickText.Line(id: UUID(), start: start, end: start, text: "Hello")
        XCTAssertTrue(try XCTUnwrap(QuickShare.text([line])).hasPrefix("DRAFT: made on iPhone, not checked. The final text comes from the Mac.\n"))
        XCTAssertNil(QuickShare.text([]))
    }
}
