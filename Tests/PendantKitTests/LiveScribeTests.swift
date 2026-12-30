import Domain
import Foundation
import XCTest
@testable import PendantKit

@MainActor
final class LiveScribeTests: XCTestCase {
    private let begin = Date(timeIntervalSince1970: 1_800_000_000)
    private var root: URL!
    private var store: LiveTextStore!
    private var engine: FalseTranscriber!
    private var plan: [LiveRecognizer] = []
    private var scribe: LiveScribe!
    private func at(_ seconds: Double) -> Date { begin.addingTimeInterval(seconds) }

    override func setUp() async throws {
        root = try PageFixtures.makeRoot("LiveScribe")
        store = LiveTextStore(libraryFolder: root)
        engine = FalseTranscriber()
        plan = [LiveRecognizer(locale: "mul-IN", languages: ["en", "hi"])]
        scribe = LiveScribe(store: store, transcriber: engine) { [unowned self] in plan }
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private func speech(_ start: Double) -> LiveEvent { .audio((0..<16_000).map { $0 % 2 == 0 ? 0.1 : -0.1 }, at: at(start)) }
    private func handle(_ events: LiveEvent...) async { for event in events { await scribe.handle(event) } }
    private func wait(_ check: () -> Bool) async { for _ in 0..<2_000 where !check() { try? await Task.sleep(for: .milliseconds(1)) } }

    func testTheTextOfASessionIsShownAndStored() async throws {
        let id = UUID()
        await handle(.began(id, at(0)), speech(10), speech(11))
        await wait { scribe.changing.first?.text == "w0 w1" }
        XCTAssertEqual(scribe.changing.map(\.text), ["w0 w1"])
        XCTAssertEqual(scribe.changing.first?.start, at(10), "the time of day of the audio, not of its arrival")
        await handle(.ended(id, at(20)))
        XCTAssertNil(scribe.session)
        XCTAssertEqual(store.sessions().first?.lines.map(\.text), ["w0 w1"])
        XCTAssertEqual(store.sessions().first?.end, at(20))
    }

    func testAGapIsALine() async {
        let id = UUID()
        await handle(.began(id, at(0)), speech(0), .gap(from: at(1), to: at(5)), speech(5), .ended(id, at(9)))
        XCTAssertEqual(store.sessions().first?.lines.map(\.isGap), [false, true, false])
    }

    func testItSavesEachFiveSeconds() async {
        let id = UUID()
        await handle(.began(id, at(0)), speech(0))
        await wait { !scribe.changing.isEmpty }
        scribe.tick(now: at(1))
        XCTAssertEqual(store.sessions().first?.lines.map(\.text), ["w0"], "text that can still change also counts when the app ends")
        await handle(speech(1))
        await wait { scribe.changing.first?.text == "w0 w1" }
        scribe.tick(now: at(4))
        XCTAssertEqual(store.sessions().first?.lines.map(\.text), ["w0"])
        scribe.tick(now: at(6))
        XCTAssertEqual(store.sessions().first?.lines.map(\.text), ["w0 w1"])
        XCTAssertNil(store.sessions().first?.end)
    }

    func testTheSameSessionGoesOnAfterItsEnd() async {
        let id = UUID()
        await handle(.began(id, at(0)), speech(0), .ended(id, at(9)), .began(id, at(2_000)), speech(2_000), .ended(id, at(2_010)))
        XCTAssertEqual(store.sessions().count, 1)
        XCTAssertEqual(store.sessions().first?.lines.map(\.start), [at(0), at(2_000)])
        XCTAssertEqual(store.sessions().first?.start, at(0))
        XCTAssertEqual(store.sessions().first?.end, at(2_010))
    }

    func testAGapBeforeTheEngineStartsIsALine() async {
        let id = UUID()
        await handle(.began(id, at(0)), speech(0), .ended(id, at(9)), .began(id, at(2_000)), .gap(from: at(1), to: at(2_000)), speech(2_000), .ended(id, at(2_010)))
        XCTAssertEqual(store.sessions().first?.lines.map(\.isGap), [false, true, false])
    }

    /// The Mac app started again in the session, and does not know which pages it missed.
    func testAfterARestartOfTheAppTheLostTimeIsAGap() async {
        let id = UUID()
        try? store.save(LiveSession(id: id, start: at(0), end: at(5), lines: [LiveLine(start: at(0), end: at(5), text: "old")]))
        await handle(.began(id, at(600)), speech(600), speech(601), .ended(id, at(610)))
        XCTAssertEqual(store.sessions().first?.lines.map(\.isGap), [false, true, false])
        XCTAssertEqual(store.sessions().first?.lines[1].end, at(600))
    }

    func testTheEngineStartsOneTimeAgain() async {
        let id = UUID()
        await handle(.began(id, at(0)), speech(0))
        await wait { !scribe.changing.isEmpty }
        await engine.fail()
        await handle(speech(1))
        await wait { scribe.changing.isEmpty }
        await handle(speech(2))
        var starts = await engine.starts
        XCTAssertEqual(starts, 2)
        XCTAssertEqual(scribe.engine, .writing)
        await engine.fail()
        await handle(speech(3))
        await wait { scribe.engine == .stopped }
        await handle(speech(4))
        starts = await engine.starts
        XCTAssertEqual(starts, 2, "not again and again")
        XCTAssertEqual(scribe.engine, .stopped)
        await handle(.ended(id, at(9)))
        XCTAssertEqual(store.sessions().first?.lines.map(\.text), ["w0", "w0"], "the text from before stays")
        await handle(.began(UUID(), at(20)), speech(20))
        XCTAssertEqual(scribe.engine, .writing, "a new session tries again")
    }

    func testAnEngineThatCannotStart() async {
        await engine.fail(always: true)
        await handle(.began(UUID(), at(0)), speech(0), speech(1), speech(2))
        let starts = await engine.starts
        XCTAssertEqual(starts, 2)
        XCTAssertEqual(scribe.engine, .stopped)
    }

    func testWithoutAModelNothingStarts() async {
        plan = []
        await handle(.began(UUID(), at(0)), speech(0))
        XCTAssertEqual(scribe.engine, .noModel)
        plan = [LiveRecognizer(locale: "en-IN", languages: ["en"])]
        await scribe.changeLanguages()
        await handle(speech(1))
        await wait { !scribe.changing.isEmpty }
        XCTAssertEqual(scribe.engine, .writing, "the model came during the session")
    }

    func testOtherLanguagesKeepTheText() async {
        let id = UUID()
        await handle(.began(id, at(0)), speech(0))
        await scribe.changeLanguages()
        await handle(speech(1), .ended(id, at(9)))
        XCTAssertEqual(store.sessions().first?.lines.map(\.text), ["w0", "w0"])
    }

    /// The app ended in the middle of a session.
    func testAtLaunchAnOpenSessionIsClosed() throws {
        let line = LiveLine(start: at(3), end: at(5), text: "hello")
        try store.save(LiveSession(id: UUID(), start: at(0), lines: [line]))
        scribe.closeOpenSessions()
        XCTAssertEqual(store.sessions().first?.end, at(5))
        XCTAssertEqual(scribe.earlier.count, 1)
    }

    func testAFinalTranscriptReplacesTheSession() async throws {
        let id = UUID()
        await handle(.began(id, at(0)), speech(0), .ended(id, at(9)))
        XCTAssertEqual(scribe.earlier.map(\.id), [id])
        let recording = LibraryRecording(title: "Talk", source: .pendant(deviceName: "Pendant"), startedAt: at(0), endedAt: at(9), processingState: .ready,
                                         transcriptSegments: [TranscriptSegment(startTime: 0, endTime: 1, text: "final")])
        scribe.clean(recordings: [recording], now: at(20))
        XCTAssertEqual(scribe.earlier, [])
        XCTAssertEqual(scribe.replaced.map(\.recordings), [[recording.id]])
        XCTAssertEqual(scribe.replaced.first?.start, at(0))
    }

    func testDeletingARecordingAlsoDeletesTheTextOnTheScreen() async {
        let id = UUID()
        await handle(.began(id, at(0)), speech(0), .gap(from: at(1), to: at(50)), speech(50))
        await wait { scribe.changing.last?.text.isEmpty == false && scribe.changing.count == 3 }
        let recording = LibraryRecording(title: "Talk", source: .pendant(deviceName: "Pendant"), startedAt: at(0), endedAt: at(2))
        scribe.deleteLines(of: [recording])
        XCTAssertEqual((scribe.finished + scribe.changing).filter { !$0.isGap }.count, 1)
        await handle(.ended(id, at(60)))
        XCTAssertEqual(store.sessions().first?.lines.filter { !$0.isGap }.map(\.start), [at(50)])
    }

    func testDeletingASession() async throws {
        let id = UUID()
        await handle(.began(id, at(0)), speech(0), .ended(id, at(9)))
        scribe.delete(id)
        XCTAssertEqual(scribe.earlier, [])
        XCTAssertEqual(store.sessions(), [])
    }

    func testAPauseEndsALine() async {
        let id = UUID()
        await handle(.began(id, at(0)), speech(0), .audio(Array(repeating: 0, count: 16_000), at: at(1)), speech(2), .ended(id, at(9)))
        XCTAssertEqual(store.sessions().first?.lines.map(\.text), ["w0", "w1"])
    }

    /// The iPhone app left the screen and came back.
    func testAfterAPauseTheNextSoundStartsTheEngineAgain() async {
        let id = UUID()
        await handle(.began(id, at(0)), speech(0))
        await scribe.pause()
        XCTAssertEqual(scribe.finished.map(\.text), ["w0"], "what was heard is finished")
        XCTAssertEqual(scribe.changing, [])
        XCTAssertEqual(scribe.engine, .idle)
        await handle(.gap(from: at(1), to: at(60)), speech(60))
        await wait { !scribe.changing.isEmpty }
        let starts = await engine.starts
        XCTAssertEqual(starts, 2)
        XCTAssertEqual(scribe.finished.map(\.isGap), [false, true])
        XCTAssertEqual(scribe.changing.map(\.start), [at(60)])
        await handle(.ended(id, at(70)))
    }

    func testAPauseGivesAStoppedEngineANewChance() async {
        await engine.fail(always: true)
        await handle(.began(UUID(), at(0)), speech(0), speech(1))
        XCTAssertEqual(scribe.engine, .stopped)
        await scribe.pause()
        XCTAssertEqual(scribe.engine, .idle)
    }

    /// The iPhone keeps the lines itself.
    func testWithoutAStoreNothingIsWritten() async {
        let bare = LiveScribe(store: nil, transcriber: engine) { [unowned self] in plan }
        var last: [String] = []
        bare.onChange = { [unowned bare] in if bare.session != nil { last = bare.finished.map(\.text) } }
        let id = UUID()
        for event in [.began(id, at(0)), speech(0), .ended(id, at(5))] as [LiveEvent] { await bare.handle(event) }
        bare.tick(now: at(9))
        XCTAssertEqual(last, ["w0"], "the last change before the end has all lines")
        XCTAssertFalse(bare.hasStoreProblem)
        XCTAssertEqual(store.sessions(), [])
    }
}
