import Foundation
import XCTest
@testable import PendantKit

/// A microphone and a clock that only the test moves.
@MainActor
final class FalseMicrophone: MicrophoneInput {
    final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var seconds: TimeInterval = 0
        var now: SoundTime { lock.withLock { MadeUpSound.time(seconds) } }
        func go(_ more: TimeInterval) { lock.withLock { seconds += more } }
    }
    struct Refused: Error {}

    let clock = Clock()
    var onSound: (@Sendable (SoundBuffer, String?) -> Void)?
    var onEvent: ((MicrophoneEvent) -> Void)?
    var connected = [Headset(id: "glasses", name: "Glasses"), Headset(id: "other", name: "Other")]
    var input: String?
    /// iOS needs time for the route.
    var routesAtOnce = true
    var refuses = false
    private(set) var asked: [String?] = []
    private(set) var isOn = false

    func headsets() throws -> [Headset] { connected }
    func begin(_ id: String?) throws {
        asked.append(id)
        if refuses { throw Refused() }
        isOn = true
        if routesAtOnce { input = id ?? "iPhone" }
    }
    func end() { (isOn, input) = (false, nil) }

    /// 100 ms for each buffer, from the input of the route or from another one.
    func play(_ seconds: TimeInterval, from other: String? = nil, level: Float = 1) {
        for _ in 0..<Int((seconds * 10).rounded()) {
            onSound?(SoundBuffer(samples: MadeUpSound.sine(1_600).map { $0 * level }, start: clock.now, inputRate: 16_000, latency: 0.1), other ?? input)
            clock.go(0.1)
        }
    }
}

@MainActor
final class MicrophoneRecorderTests: XCTestCase {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("recorder-\(UUID().uuidString)", isDirectory: true)
    private let microphone = FalseMicrophone()
    private final class Space: @unchecked Sendable { var bytes: Int64? = 50_000_000_000 }
    private let space = Space()
    private lazy var store = SoundPartStore(folder: folder)
    private lazy var recorder = MicrophoneRecorder(input: microphone, store: store, freeSpace: { [space] in space.bytes }, clock: { [clock = microphone.clock] in clock.now })

    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    /// All sound until now was handled, as in a real second.
    private func look() async {
        await recorder.saved()
        recorder.tick()
    }
    /// With 1 second of sound.
    private func start() async {
        recorder.start("glasses")
        await sound()
    }
    /// The route is there, and then the sound.
    private func sound() async {
        await look()
        XCTAssertEqual(recorder.state, .starting)
        microphone.play(1)
        await look()
        XCTAssertEqual(recorder.state, .recording)
    }
    private func only() throws -> SoundRecording {
        XCTAssertEqual(store.recordings().count, 1)
        return try XCTUnwrap(store.recordings().first)
    }
    private func headers() throws -> [SoundPart.Header] { try store.parts(of: only().id).map(\.header) }

    func testARecordingFromStartToStop() async throws {
        await start()
        microphone.play(6)
        await look()
        XCTAssertEqual(recorder.seconds, 7, accuracy: 0.11)
        XCTAssertGreaterThan(recorder.level, 0.5)
        await recorder.stop()
        XCTAssertEqual(recorder.state, .off)
        XCTAssertEqual(recorder.lastEnd, .person)
        XCTAssertFalse(microphone.isOn)
        XCTAssertEqual(try only().audio, 7, accuracy: 0.001)
        XCTAssertTrue(try only().isClosed)
    }

    private final class Copies: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [SoundBuffer] = []
        var seconds: TimeInterval { lock.withLock { all.reduce(0) { $0 + $1.seconds } } }
        func add(_ one: SoundBuffer) { lock.withLock { all.append(one) } }
    }

    /// The live text gets the sound of the recording and no other: not of another input, and not of a pause.
    func testTheCopyIsTheSoundThatIsSaved() async throws {
        let copies = Copies()
        recorder.copy = { copies.add($0) }
        await start()
        microphone.play(2)
        await look()
        microphone.play(0.5, from: "iPhone")
        await look()
        XCTAssertEqual(recorder.state, .paused(.notConnected))
        microphone.play(1)
        await look()
        await recorder.stop()
        XCTAssertGreaterThan(copies.seconds, 2.5)
        XCTAssertEqual(copies.seconds, try only().audio, accuracy: 0.001)
    }

    func testNothingIsStoredBeforeTheRouteSettled() async throws {
        microphone.routesAtOnce = false
        recorder.start("glasses")
        microphone.input = "iPhone"
        microphone.play(1)
        await look()
        XCTAssertEqual(recorder.state, .starting)
        microphone.input = "glasses"
        microphone.play(1)
        await sound()
        await recorder.stop()
        XCTAssertEqual(try only().audio, 1, accuracy: 0.001)
    }

    func testAnotherInputEndsTheStartAfter5Seconds() async {
        microphone.routesAtOnce = false
        microphone.input = "other"
        recorder.start("glasses")
        microphone.play(4.9)
        await look()
        XCTAssertEqual(recorder.state, .starting)
        microphone.play(0.2)
        await look()
        XCTAssertEqual(recorder.state, .off)
        XCTAssertEqual(recorder.lastEnd, .notTheHeadset)
        XCTAssertFalse(microphone.isOn)
        XCTAssertEqual(store.recordings(), [])
    }

    func testAHeadsetThatIsNotThere() async {
        microphone.connected = []
        recorder.start("glasses")
        XCTAssertEqual(recorder.state, .off)
        XCTAssertEqual(recorder.lastEnd, .noHeadset)
        XCTAssertEqual(microphone.asked, [])
    }

    func testARefusedStart() async {
        microphone.refuses = true
        recorder.start("glasses")
        XCTAssertEqual(recorder.state, .off)
        XCTAssertEqual(recorder.lastEnd, .refused)
        XCTAssertFalse(microphone.isOn)
    }

    /// The route can change in the middle of a buffer, so the last one before the change is not sure.
    func testTheBufferBeforeALostHeadsetIsThrownAway() async throws {
        await start()
        microphone.play(1)
        microphone.play(3, from: "iPhone")
        await recorder.stop()
        XCTAssertEqual(try only().audio, 1.9, accuracy: 0.001)
    }

    func testTheSoundOfAnotherMicrophoneIsNeverStored() async throws {
        await start()
        microphone.input = "iPhone"
        microphone.play(2)
        await look() // no event came
        XCTAssertEqual(recorder.state, .paused(.notConnected))
        microphone.play(2)
        await recorder.stop()
        XCTAssertEqual(try only().audio, 0.9, accuracy: 0.001)
    }

    /// The route was wrong for a moment only, and nobody saw it. The sound after it is not taken before a new look.
    func testAWrongInputForAMomentIsAPause() async throws {
        await start()
        microphone.play(0.1, from: "iPhone")
        microphone.play(1)
        await look()
        XCTAssertNotEqual(recorder.state, .recording)
        await recorder.stop()
        XCTAssertEqual(try only().audio, 0.9, accuracy: 0.001)
    }

    func testItGoesOnWhenTheHeadsetReturns() async throws {
        await start()
        microphone.connected = []
        microphone.input = "iPhone"
        microphone.onEvent?(.inputsChanged)
        XCTAssertEqual(recorder.state, .paused(.notConnected))
        XCTAssertTrue(microphone.isOn, "or iOS stops the app in the background")
        XCTAssertEqual(microphone.asked.last, .some(nil))
        microphone.play(20)
        await look()
        XCTAssertEqual(recorder.state, .paused(.notConnected))
        microphone.connected = [Headset(id: "glasses", name: "Glasses")]
        microphone.onEvent?(.inputsChanged)
        await sound()
        await recorder.stop()
        XCTAssertEqual(try headers().map(\.gapBefore), [nil, .notConnected])
        XCTAssertEqual(try headers()[1].start.seconds(since: headers()[0].start), 21, accuracy: 0.01)
    }

    /// The event of iOS did not come.
    func testItLooksForTheHeadsetByItself() async {
        await start()
        microphone.connected = []
        microphone.input = "iPhone"
        await look()
        microphone.connected = [Headset(id: "glasses", name: "Glasses")]
        microphone.play(6)
        await look()
        await sound()
    }

    func testACallPausesAndGoesOn() async throws {
        await start()
        microphone.onEvent?(.interrupted)
        XCTAssertEqual(recorder.state, .paused(.interrupted))
        microphone.clock.go(60)
        let asked = microphone.asked.count
        await look()
        XCTAssertEqual(microphone.asked.count, asked, "it does not take the microphone from a call or another app")
        microphone.onEvent?(.interruptionEnded)
        await sound()
        await recorder.stop()
        XCTAssertEqual(try headers().map(\.gapBefore), [nil, .interrupted])
    }

    func testARefusedMicrophoneNeedsTheAppAndOpeningItGoesOn() async throws {
        await start()
        microphone.onEvent?(.interrupted)
        microphone.refuses = true
        microphone.onEvent?(.interruptionEnded)
        XCTAssertEqual(recorder.state, .paused(.needsTheApp))
        await recorder.saved()
        XCTAssertEqual(store.recordings().first?.audio ?? 0, 0.9, accuracy: 0.001, "the sound before the call is on the disk")
        microphone.refuses = false
        recorder.appOpened()
        await sound()
        await recorder.stop()
        XCTAssertEqual(try headers().count, 2)
    }

    /// iOS does not always say that a call ended.
    func testOpeningTheAppAfterACallGoesOn() async {
        await start()
        microphone.onEvent?(.interrupted)
        recorder.appOpened()
        await sound()
    }

    func testAPauseOf10MinutesEnds() async throws {
        await start()
        microphone.onEvent?(.interrupted)
        microphone.clock.go(599)
        await look()
        XCTAssertEqual(recorder.state, .paused(.interrupted))
        microphone.clock.go(2)
        await look()
        XCTAssertEqual(recorder.state, .off)
        XCTAssertEqual(recorder.lastEnd, .pauseTooLong)
        await recorder.saved()
        XCTAssertTrue(try only().isClosed)
    }

    /// iOS stopped the app during the call, and the person opens it an hour later.
    func testOpeningAfterALongPauseDoesNotGoOn() async {
        await start()
        microphone.onEvent?(.interrupted)
        microphone.clock.go(3_600)
        microphone.onEvent?(.interruptionEnded)
        recorder.appOpened()
        XCTAssertEqual(recorder.state, .off)
        XCTAssertEqual(recorder.lastEnd, .pauseTooLong)
    }

    /// Tries that fail do not begin the 10 minutes again.
    func testTheTimeOfAPauseCountsFromItsBegin() async {
        await start()
        microphone.connected = []
        microphone.input = "iPhone"
        for _ in 0..<61 {
            await look()
            microphone.clock.go(10)
        }
        await look()
        XCTAssertEqual(recorder.lastEnd, .pauseTooLong)
    }

    func testStopDuringTheStartRecordsNothing() async {
        microphone.routesAtOnce = false
        recorder.start("glasses")
        await recorder.stop()
        microphone.input = "glasses"
        microphone.play(6)
        await look()
        XCTAssertEqual(recorder.state, .off)
        XCTAssertEqual(store.recordings(), [])
    }

    func testStopDuringAPauseClosesTheRecording() async throws {
        await start()
        microphone.onEvent?(.interrupted)
        await recorder.stop()
        microphone.onEvent?(.interruptionEnded)
        recorder.appOpened()
        XCTAssertEqual(recorder.state, .off)
        XCTAssertFalse(microphone.isOn)
        XCTAssertTrue(try only().isClosed)
    }

    func testNoSpaceMeansNoStart() async {
        space.bytes = 999_000_000
        recorder.start("glasses")
        XCTAssertEqual(recorder.state, .off)
        XCTAssertEqual(recorder.lastEnd, .noSpace)
    }

    func testNoSpaceEndsAndKeepsTheParts() async throws {
        await start()
        microphone.play(5)
        space.bytes = 900_000_000
        await look()
        XCTAssertEqual(recorder.lastEnd, .noSpace)
        await recorder.saved()
        XCTAssertEqual(try only().audio, 6, accuracy: 0.001)
        XCTAssertTrue(try only().isClosed)
    }

    func testASaveThatFailsEnds() async throws {
        await start()
        // A file is where the folder of the recordings must be.
        try Data().write(to: folder)
        microphone.play(6)
        await recorder.saved()
        await look()
        XCTAssertEqual(recorder.state, .off)
        XCTAssertEqual(recorder.lastEnd, .cannotSave)
        XCTAssertFalse(microphone.isOn)
    }

    /// The headset is there and sends only zeros from the first moment.
    func testNoSoundFromTheBeginningShowsAfter5Seconds() async {
        recorder.start("glasses")
        await look()
        microphone.play(4, level: 0)
        await look()
        XCTAssertEqual(recorder.state, .recording)
        XCTAssertFalse(recorder.isSilent)
        microphone.play(2, level: 0)
        await look()
        XCTAssertTrue(recorder.isSilent)
        microphone.play(1)
        await look()
        XCTAssertFalse(recorder.isSilent)
    }

    /// A headset can send zeros while nobody speaks, so after the first sound the hint comes later.
    func testAPauseInTheSpeechShowsAfter15Seconds() async {
        await start()
        microphone.play(14, level: 0)
        await look()
        XCTAssertFalse(recorder.isSilent)
        microphone.play(2, level: 0)
        await look()
        XCTAssertTrue(recorder.isSilent)
    }

    /// One bump at the beginning does not calm the person for hours.
    func testALongSilenceIsAProblemAgain() async {
        await start()
        microphone.play(20, level: 0)
        await look()
        XCTAssertTrue(recorder.isSilent && recorder.wasHeard)
        microphone.play(45, level: 0)
        await look()
        XCTAssertTrue(recorder.isSilent)
        XCTAssertFalse(recorder.wasHeard)
    }

    /// Nobody can hear this, and the check of the recording says "No sound" too.
    func testSoundThatNobodyCanHearIsSilence() async {
        recorder.start("glasses")
        await look()
        microphone.play(6, level: 0.001)
        await look()
        XCTAssertTrue(recorder.isSilent)
    }

    /// The first real clip had them, and nothing else. They kept the hint away.
    func testClicksDoNotHideTheSilence() async {
        recorder.start("glasses")
        await look()
        for _ in 0..<60 {
            microphone.onSound?(SoundBuffer(samples: (0..<1_600).map { $0 < 48 ? 0.05 : 0 }, start: microphone.clock.now, inputRate: 16_000, latency: 0.1), "glasses")
            microphone.clock.go(0.1)
        }
        await look()
        XCTAssertTrue(recorder.isSilent)
        XCTAssertEqual(recorder.level, 0)
    }

    func testTheLogHasTheLevelsOfARecordingAndNothingElse() async {
        var notes: [String] = []
        recorder.note = { notes.append($0) }
        await start()
        microphone.play(4, level: 0)
        await recorder.stop()
        XCTAssertNotNil(notes.last?.wholeMatch(of: #/microphone: recorded seconds=5 peak-db=-8 average-db=-18 loudest-db=-11 silent-seconds=4 zero-percent=80 low-db=-18 high-db=-[0-9]+/#), "\(notes)")
    }

    func testARecordingWithoutSoundHasNoLevelsInTheLog() async {
        var notes: [String] = []
        recorder.note = { notes.append($0) }
        recorder.start("glasses")
        await recorder.stop()
        XCTAssertFalse(notes.contains { $0.contains("recorded") })
    }

    func testNoBuffersFor5SecondsStartTheEngineAgain() async throws {
        await start()
        await look()
        microphone.clock.go(6)
        await look()
        XCTAssertEqual(microphone.asked, ["glasses", "glasses"])
        await sound()
        await recorder.stop()
        XCTAssertEqual(try headers().map(\.gapBefore), [nil, .lost])
    }

    func testAStoppedEngineStartsAgain() async {
        await start()
        microphone.onEvent?(.engineStopped)
        await look()
        XCTAssertEqual(microphone.asked, ["glasses", "glasses"])
        await sound()
    }

    /// The route settles, and the sample rate changes with it. The 5 seconds do not begin again each time.
    func testAnEngineThatStopsDuringTheStart() async {
        microphone.routesAtOnce = false
        microphone.input = "iPhone"
        recorder.start("glasses")
        for _ in 0..<12 {
            microphone.clock.go(0.5)
            microphone.onEvent?(.engineStopped)
            await look()
        }
        XCTAssertGreaterThan(microphone.asked.count, 5)
        XCTAssertEqual(recorder.state, .off)
        XCTAssertEqual(recorder.lastEnd, .notTheHeadset)
    }

    /// Starting the engine can stop it again. This must not go round without an end.
    func testAnEngineThatStopsDuringAPauseIsStartedLater() async {
        await start()
        microphone.connected = []
        microphone.input = "iPhone"
        microphone.onEvent?(.inputsChanged)
        let asked = microphone.asked.count
        microphone.onEvent?(.engineStopped)
        microphone.onEvent?(.engineStopped)
        XCTAssertEqual(microphone.asked.count, asked)
        microphone.clock.go(6)
        await look()
        XCTAssertEqual(microphone.asked.count, asked + 1)
        XCTAssertEqual(microphone.asked.last, .some(nil))
    }

    /// The route is right, but the headset sends nothing: the screen must not say that it records.
    func testAHeadsetWithoutSoundIsNotARecording() async {
        recorder.start("glasses")
        await look()
        microphone.clock.go(4.9)
        await look()
        XCTAssertEqual(recorder.state, .starting)
        microphone.clock.go(0.2)
        await look()
        XCTAssertEqual(recorder.state, .off)
        XCTAssertEqual(recorder.lastEnd, .notTheHeadset)
        XCTAssertEqual(store.recordings(), [])
    }

    func testAHeadsetThatStopsSendingIsAPauseWithAnEnd() async throws {
        await start()
        var states: [MicrophoneRecorder.State] = []
        recorder.changed = { [weak recorder] in if let state = recorder?.state, states.last != state { states.append(state) } }
        for _ in 0..<130 {
            microphone.clock.go(5)
            await look()
        }
        XCTAssertTrue(states.contains(.paused(.notConnected)))
        XCTAssertFalse(states.dropFirst().contains(.recording))
        XCTAssertEqual(recorder.lastEnd, .pauseTooLong)
    }

    /// Each start in the background is one that iOS can refuse.
    func testTheEngineOfAPauseIsLeftAlone() async {
        await start()
        microphone.connected = []
        microphone.input = "iPhone"
        microphone.onEvent?(.inputsChanged)
        let asked = microphone.asked.count
        for _ in 0..<10 {
            microphone.clock.go(6)
            await look()
        }
        XCTAssertEqual(microphone.asked.count, asked)
        XCTAssertEqual(recorder.state, .paused(.notConnected))
    }

    /// Without the engine, iOS stops the app, and it cannot see that the headset returns.
    func testAPauseWithoutAnEngineNeedsTheApp() async {
        await start()
        microphone.connected = []
        microphone.input = "iPhone"
        microphone.refuses = true
        microphone.onEvent?(.inputsChanged)
        XCTAssertEqual(recorder.state, .paused(.needsTheApp))
        microphone.refuses = false
        recorder.appOpened()
        XCTAssertEqual(recorder.state, .paused(.notConnected))
        XCTAssertTrue(microphone.isOn)
    }

    func testTheLogHasNoNameOfAHeadset() async {
        var lines: [String] = []
        recorder.note = { lines.append($0) }
        await start()
        microphone.onEvent?(.interrupted)
        await recorder.stop()
        XCTAssertFalse(lines.isEmpty)
        XCTAssertFalse(lines.contains { $0.localizedCaseInsensitiveContains("glasses\"") || $0.contains("Glasses") })
    }
}
