import Domain
import Foundation
import UIKit
import XCTest
@testable import Pendant
@testable import PendantKit

/// It hears one word in each piece of sound.
actor WordEngine: LiveTranscriber {
    private(set) var starts = 0, heard: TimeInterval = 0
    private var output: AsyncThrowingStream<LivePiece, Error>.Continuation?
    private var recognizer: LiveRecognizer?, words: [LiveWord] = [], fails = false
    func setFails(_ fails: Bool) { self.fails = fails }

    func start(_ recognizers: [LiveRecognizer]) async throws -> AsyncThrowingStream<LivePiece, Error> {
        starts += 1
        if fails { throw CocoaError(.featureUnsupported) }
        (recognizer, words) = (recognizers[0], [])
        let (pieces, output) = AsyncThrowingStream.makeStream(of: LivePiece.self)
        self.output = output
        return pieces
    }
    func hear(_ samples: [Float], at time: TimeInterval) async {
        heard += Double(samples.count) / 16_000
        guard let recognizer else { return }
        words.append(LiveWord(text: " secret", start: time, end: time + 0.3, confidence: 0.9))
        output?.yield(LivePiece(recognizer: recognizer, words: words, end: time + 1.5, isFinal: false))
    }
    func finish() async {
        if let recognizer, let last = words.last { output?.yield(LivePiece(recognizer: recognizer, words: words, end: last.end, isFinal: true)) }
        output?.finish()
        (output, words) = (nil, [])
    }
}

@MainActor
final class LiveTests: XCTestCase {
    private let mac = PhoneLinkCode(host: "100.64.0.1", port: 8765, key: String(repeating: "a", count: 64))
    private let begin = Date(timeIntervalSince1970: 1_800_000_000)
    private let engine = WordEngine()
    private var made: MadeUpPages!
    private var log: [String] = [], kept: [QuickText] = [], hasLanguage = true, screen: [Bool] = [], turns: [Bool] = []
    private var extraTimes = 0, isThere = true
    private let settings = UserDefaults(suiteName: "LiveTests")!

    override func setUp() async throws {
        made = try MadeUpPages()
        settings.removePersistentDomain(forName: "LiveTests")
    }
    private func at(_ seconds: Double) -> Date { begin.addingTimeInterval(seconds) }
    private func until(_ what: () async -> Bool) async { for _ in 0..<500 where !(await what()) { try? await Task.sleep(for: .milliseconds(10)) } }

    private func makeLive() -> Live {
        let system = ExtraTime.System(begin: { [weak self] _, _ in self?.extraTimes += 1; return UIBackgroundTaskIdentifier(rawValue: 7) }, end: { [weak self] _ in self?.extraTimes -= 1 })
        let live = Live(transcriber: engine, system: system, settings: settings) { [weak self] in self?.hasLanguage == true ? [LiveRecognizer(locale: "mul-IN", languages: ["en"])] : [] }
        live.note = { [weak self] in self?.log.append($0) }
        live.devices = [.pendant(isThere: { [weak self] in self?.isThere == true }, isConnected: { true }, keep: { [weak self] in self?.kept.append($0) })]
        live.keepScreenOn = { [weak self] in self?.screen.append($0) }
        live.turned = { [weak self, weak live] in self?.turns.append(live?.isBusy == true) }
        return live
    }

    private func page(_ index: Int, at time: Date) throws -> PendantPageIngestion {
        let data = MadeUpPage.data(at: time), record = try made.page(index, data: data, at: 0)
        return PendantPageIngestion(result: .stored(record), storageBuffer: PendantStorageBuffer(ingestType: nil, session: 1, run: 2, sequence: UInt64(index), pageIndex: UInt64(index), flashPage: data, pageError: nil), summary: try FlashPageParser().decode(data), arrivedHash: record.rawPageHash)
    }
    private func words(_ live: Live) -> Int { (live.lines + live.changing).reduce(0) { $0 + $1.text.split(separator: " ").count } }

    func testGoLiveNeedsADevice() {
        isThere = false
        let live = makeLive()
        XCTAssertEqual(live.there, [])
        live.start(now: begin)
        XCTAssertFalse(live.isOn)
        isThere = true
        live.look()
        XCTAssertEqual(live.there.map(\.name), ["Pendant"])
        live.start(now: begin)
        XCTAssertTrue(live.isOn)
    }

    func testThePageSaysWhatIsMissing() {
        func title(_ state: LiveWatch.State, _ engine: LiveScribe.Engine = .writing, _ language: QuickLanguage? = .ready("mul-IN"), downloads: Bool = false) -> String {
            LiveWords(LiveDevice.pendantSays(state), engine, language, isDownloading: downloads).title
        }
        XCTAssertEqual(title(.live), "Live")
        XCTAssertEqual(title(.waiting), "Waiting for speech")
        XCTAssertEqual(title(.noNewAudio), "No new sound")
        XCTAssertEqual(title(.olderFirst(minutes: 12)), "Older sound comes first")
        XCTAssertEqual(LiveDevice.pendantSays(.olderFirst(minutes: 12)).detail?.contains("12 min"), true)
        XCTAssertEqual(title(.wrongClock), "The clock of the Pendant is wrong")
        XCTAssertEqual(title(.noPendant), "The Pendant is not connected")
        XCTAssertEqual(title(.live, .noModel, .needsDownload("mul-IN")), "The language file is missing")
        XCTAssertEqual(title(.live, .noModel, .needsDownload("mul-IN"), downloads: true), "The language file is coming")
        XCTAssertEqual(title(.live, .noModel, QuickLanguage.none), "No live text")
        XCTAssertEqual(title(.live, .stopped), "The live text stopped")
        XCTAssertEqual(title(.live, .idle, nil), "Live", "the engine did not answer yet")
    }

    func testTheTextComesAndStaysAfterStop() async throws {
        let live = makeLive()
        live.start(now: begin)
        XCTAssertTrue(live.asksPage)
        for index in 0..<3 { live.take(try page(index, at: at(Double(index) * 1.5)), now: at(Double(index) * 1.5 + 2)) }
        XCTAssertEqual(live.state, .live)
        await until { words(live) == 3 }
        XCTAssertEqual((live.lines + live.changing).first?.start, begin, "the time of day of the sound")
        live.stop(now: at(6))
        XCTAssertFalse(live.isOn)
        XCTAssertTrue(live.isBusy, "the engine writes its last words")
        await until { !live.isBusy }
        XCTAssertEqual(words(live), 3)
        XCTAssertEqual(live.changing, [])
        XCTAssertEqual(turns, [true, false])
        let text = try XCTUnwrap(kept.last)
        XCTAssertTrue(text.isLive)
        XCTAssertEqual(text.lines.map(\.start), live.lines.map(\.start))
        XCTAssertEqual(text.pages.map(\.pageIndex), [0, 2])
        XCTAssertEqual(text.span, DateInterval(start: begin, end: at(4.5)))
        XCTAssertEqual(log, ["live: start", "live: device=pendant", "live: no new audio", "live: live", "live: ended"])
        XCTAssertFalse(log.joined().contains("secret"))
    }

    /// The engine never runs in the background. The sound waits, and gets its text at the return.
    func testAwayFromTheScreenTheEngineRests() async throws {
        let live = makeLive()
        live.start(now: begin)
        live.take(try page(0, at: begin), now: at(2))
        await until { words(live) == 1 }
        live.activeChanged(false, now: at(3))
        XCTAssertEqual(extraTimes, 1)
        await until { extraTimes == 0 }
        XCTAssertEqual(kept.last?.lines.count, 1, "iOS can end the app now")
        let before = await engine.heard
        for index in 1..<5 { live.take(try page(index, at: at(Double(index) * 1.5)), now: at(200)) }
        live.tick(at(201))
        try await Task.sleep(for: .milliseconds(50))
        var (heard, starts) = (await engine.heard, await engine.starts)
        XCTAssertEqual(heard, before)
        XCTAssertEqual(starts, 1)
        live.activeChanged(true, now: at(300))
        await until { words(live) == 5 }
        (heard, starts) = (await engine.heard, await engine.starts)
        XCTAssertEqual(words(live), 5)
        XCTAssertEqual(starts, 2)
        XCTAssertFalse(live.lines.contains { $0.isGap })
    }

    func testOnlyTheLastTenMinutesWait() async throws {
        let live = makeLive()
        live.start(now: begin)
        live.take(try page(0, at: begin), now: at(2))
        live.activeChanged(false, now: at(3))
        for index in 1...500 { live.take(try page(index, at: at(Double(index) * 1.5)), now: at(Double(index) * 1.5 + 2)) }
        live.activeChanged(true, now: at(760))
        await until { live.lines.contains { $0.isGap } }
        let gap = try XCTUnwrap(live.lines.first { $0.isGap })
        XCTAssertEqual(gap.start, at(1.5))
        XCTAssertEqual(gap.end, at(151.5))
        XCTAssertFalse(kept.contains { $0.lines.contains { $0.text.isEmpty } }, "a gap is no line of a draft")
    }

    /// iOS wakes the app now and then. The session must not end there, or the sound that waits is lost.
    func testTheEndAwayFromTheScreenWaitsForTheReturn() async throws {
        let live = makeLive()
        live.start(now: begin)
        live.activeChanged(false, now: at(1))
        live.take(try page(0, at: begin), now: at(2))
        live.tick(at(1_000))
        XCTAssertTrue(live.isOn)
        try await Task.sleep(for: .milliseconds(50))
        let starts = await engine.starts
        XCTAssertEqual(starts, 0)
        live.activeChanged(true, now: at(2_000))
        XCTAssertFalse(live.isOn, "no page came for 15 minutes")
        await until { !live.isBusy }
        XCTAssertEqual(words(live), 1)
        XCTAssertEqual(kept.last?.lines.count, 1)
    }

    /// After a new connection, the Pendant sends its pages again, the oldest first.
    func testPagesThatComeAgainDoNotPushTheWaitingSoundOut() async throws {
        let live = makeLive()
        live.start(now: begin)
        func take(_ index: Int, now: Double) {
            let chunk = LiveChunk(number: index, previous: index - 1, start: at(Double(index) * 1.5), samples: 24_000, packets: Array(repeating: Data([0xF8]), count: 75))
            live.take(.chunk(chunk), of: PendantPageIdentity(deviceID: "test", sessionID: "1", runID: "2", sequence: index, pageIndex: index), now: at(now))
        }
        for index in 0..<500 { take(index, now: Double(index) * 1.5 + 2) }
        live.activeChanged(false, now: at(752))
        for index in 500..<700 { take(index, now: Double(index) * 1.5 + 2) }
        for index in 0..<700 { take(index, now: 1_100) }
        XCTAssertEqual(live.state, .olderFirst(minutes: 1), "old sound is not live")
        live.activeChanged(true, now: at(1_111))
        await until { words(live) == 700 }
        XCTAssertEqual(words(live), 700)
        XCTAssertFalse(live.lines.contains { $0.isGap })
        live.stop(now: at(1_112))
        await until { !live.isBusy }
        XCTAssertEqual(kept.last?.pages.map(\.pageIndex), [0, 699])
    }

    func testTryAgainShowsAtOnce() async throws {
        await engine.setFails(true)
        let live = makeLive()
        live.start(now: begin)
        for index in 0..<2 { live.take(try page(index, at: at(Double(index) * 1.5)), now: at(3)) }
        await until { live.engine == .stopped }
        live.newEngine()
        await until { live.engine == .idle }
        XCTAssertEqual(live.engine, .idle, "also before the next sound")
    }

    func testGoLiveOnTheOpenPageAsksForNoSecondPage() {
        let live = makeLive()
        live.start(now: begin, opensPage: false)
        XCTAssertTrue(live.isOn)
        XCTAssertFalse(live.asksPage)
    }

    func testTheTextStartsWhenTheLanguageFileCame() async throws {
        hasLanguage = false
        let live = makeLive()
        live.start(now: begin)
        live.take(try page(0, at: begin), now: at(2))
        await until { live.engine == .noModel }
        XCTAssertEqual(words(live), 0)
        hasLanguage = true
        live.newEngine()
        live.take(try page(1, at: at(1.5)), now: at(3))
        await until { words(live) == 1 }
        XCTAssertEqual(words(live), 1)
        XCTAssertEqual(live.engine, .writing)
    }

    func testTryAgainAfterTheEngineFailed() async throws {
        await engine.setFails(true)
        let live = makeLive()
        live.start(now: begin)
        for index in 0..<2 { live.take(try page(index, at: at(Double(index) * 1.5)), now: at(3)) }
        await until { live.engine == .stopped }
        XCTAssertEqual(live.engine, .stopped)
        await engine.setFails(false)
        live.newEngine()
        live.take(try page(2, at: at(3)), now: at(5))
        await until { words(live) == 1 }
        XCTAssertEqual(words(live), 1)
    }

    func testDeletedSoundLosesItsText() async throws {
        let live = makeLive()
        live.start(now: begin)
        live.take(try page(0, at: begin), now: at(2))
        await until { words(live) == 1 }
        live.remove(DateInterval(start: begin, end: at(60)), of: "pendant")
        XCTAssertEqual(words(live), 0)
        live.stop(now: at(5))
        await until { !live.isBusy }
        XCTAssertEqual(words(live), 0)
        XCTAssertEqual(kept.last?.lines ?? [], [])
    }

    func testTheScreenStaysOnOnlyWhileSomebodyReads() throws {
        let live = makeLive()
        live.start(now: .now)
        XCTAssertEqual(screen.last ?? false, false)
        live.isPageVisible = true
        XCTAssertEqual(screen.last, true)
        live.tick(.now.addingTimeInterval(299))
        XCTAssertEqual(screen.last, true)
        live.tick(.now.addingTimeInterval(301))
        XCTAssertEqual(screen.last, false, "a forgotten page")
        live.tick(.now)
        XCTAssertEqual(screen.last, true)
        live.stop()
        XCTAssertEqual(screen.last, false)
    }

    /// The same pages, with live on and off, give the same stored files and the same list for the Mac.
    func testLivePagesNeverReachTheUploadQueue() async throws {
        func run(live isOn: Bool) async throws -> (files: [String: String], next: [String], waiting: Int, words: Int) {
            made = try MadeUpPages()
            var queue = try UploadQueue(file: made.file("confirmed"))
            let live = makeLive()
            if isOn { live.start(now: begin) }
            for index in 0..<4 {
                let one = try page(index, at: at(Double(index) * 1.5))
                live.take(one, now: at(Double(index) * 1.5 + 2))
                if case .stored(let record) = one.result { queue.add([record]) }
            }
            if isOn { await until { words(live) == 4 } }
            live.stop(now: at(8))
            await until { !live.isBusy }
            let files = Dictionary(uniqueKeysWithValues: made.ledger.records.map { ($0.key, $0.rawPageHash) })
            return (files, queue.next(limit: 10, inFlight: []).map(\.key), queue.waiting, words(live))
        }
        let with = try await run(live: true), without = try await run(live: false)
        XCTAssertEqual(with.words, 4)
        XCTAssertEqual(without.words, 0)
        XCTAssertEqual(with.files, without.files)
        XCTAssertEqual(with.next, without.next)
        XCTAssertEqual(with.waiting, 4, "live text confirms nothing")
        XCTAssertEqual(without.waiting, 4)
    }

    /// The iPhone app does not use this way now. The Mac still answers it.
    func testTheAnswersOfTheMac() async {
        let asked = Locked<URLRequest?>(nil)
        func reply(_ status: Int, _ body: String = "{}") async -> String {
            FakeMac.answer = { request, _ in asked.value = request; return (status, Data(body.utf8)) }
            let settings = FakeMac.settings
            let request = LiveRequest(session: UUID(), source: "test", state: .noNewAudio, chunks: [])
            return switch await MacClient(FakeMac.link, session: URLSession(configuration: settings)).live(request) {
            case .taken(let answer): "taken \(answer.taken.map(String.init) ?? "nil") \(answer.stop)"
            case .notFound: "not found"
            case .wrongKey: "wrong key"
            case .failed: "failed"
            }
        }
        var got = await reply(200, #"{"taken":7,"stop":true}"#)
        XCTAssertEqual(got, "taken 7 true")
        XCTAssertEqual(asked.value?.url?.path(), "/v1/live")
        XCTAssertEqual(asked.value?.httpMethod, "POST")
        XCTAssertEqual(asked.value?.timeoutInterval, 5)
        got = await reply(404)
        XCTAssertEqual(got, "not found")
        got = await reply(401)
        XCTAssertEqual(got, "wrong key")
        got = await reply(503)
        XCTAssertEqual(got, "failed")
        got = await reply(200, "nonsense")
        XCTAssertEqual(got, "failed")
    }
}
