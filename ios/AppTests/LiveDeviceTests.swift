import Domain
import Foundation
import XCTest
@testable import Pendant
@testable import PendantKit

/// The choice of the device for the live text: with two false devices, and with the glasses on a false microphone.
@MainActor
final class LiveDeviceTests: XCTestCase {
    private final class FalseHeadset: MicrophoneInput {
        struct Refused: Error {}
        var onSound: (@Sendable (SoundBuffer, String?) -> Void)?
        var onEvent: ((MicrophoneEvent) -> Void)?
        var connected = [Headset(id: "one", name: "Ray-Ban Meta")]
        var input: String?
        var refuses = false, level: Float = 0.3
        private(set) var begins = 0
        private var sending: Task<Void, Never>?
        func headsets() throws -> [Headset] { connected }
        func begin(_ id: String?) throws {
            if refuses { throw Refused() }
            begins += 1
            input = id ?? "iPhone"
            sending?.cancel()
            sending = Task { [weak self] in
                while !Task.isCancelled, let self {
                    onSound?(SoundBuffer(samples: (0..<1_600).map { self.level * sin(Float($0) / 5) }, start: GlassesClock.now.adding(-0.1), inputRate: 16_000, latency: 0), input)
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }
        }
        func end() { (input, sending) = (nil, { sending?.cancel(); return nil }()) }
    }

    /// No drafts: only the live text gives words.
    private struct NoEngine: QuickEngine {
        func language() async -> QuickLanguage { .none }
        func download(_ language: String) async throws {}
        func pieces(in file: URL, language: String) async throws -> [LivePiece] { [] }
    }

    private struct NoFinder: SpeechFinder {
        func add(_ samples: [Float]) {}
        func finish() -> TimeInterval { 1 }
    }

    private let home = FileManager.default.temporaryDirectory.appendingPathComponent("live-device-\(UUID().uuidString)", isDirectory: true)
    private let suite = "live-device-\(UUID().uuidString)"
    private lazy var settings = UserDefaults(suiteName: suite)!
    private let engine = WordEngine(), headset = FalseHeadset()
    private let begin = Date(timeIntervalSince1970: 1_800_000_000)
    private var glasses: Glasses!, clips: ClipTexts!, live: Live!
    private var pendantTexts: [QuickText] = [], isThere = ["a": true, "b": true], calls: [String] = [], kept: [String: [String]] = [:], turns: [Bool] = []

    override func tearDown() async throws {
        live?.stop()
        await glasses?.stop()
        settings.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: home)
    }

    private func until(_ what: () async -> Bool) async { for _ in 0..<800 where !(await what()) { try? await Task.sleep(for: .milliseconds(10)) } }
    private func words(_ lines: [LiveLine]) -> Int { lines.reduce(0) { $0 + $1.text.split(separator: " ").count } }
    private var shown: Int { words(live.lines + live.changing) }

    private func makeLive() -> Live {
        let live = Live(transcriber: engine, system: .init(begin: { _, _ in .invalid }, end: { _ in }), settings: settings) { [LiveRecognizer(locale: "mul-IN", languages: ["en"])] }
        live.turned = { [weak self, weak live] in self?.turns.append(live?.isBusy == true) }
        return live
    }

    // MARK: Two false devices

    private func falseDevice(_ id: String) -> LiveDevice {
        LiveDevice(id: id, name: id.uppercased(), isThere: { [weak self] in self?.isThere[id] == true }, says: { LiveSays(title: "\(id) \($0)", isLive: true) },
                   begin: { [weak self] in self?.calls.append("begin \(id)"); return nil }, end: { [weak self] in self?.calls.append("end \(id) \($0)") },
                   keep: { [weak self] in self?.kept[id] = $0.lines.map(\.text) })
    }
    private func sound(_ seconds: Double) -> SoundBuffer {
        SoundBuffer(samples: Array(repeating: 0.1, count: 8_000), start: SoundTime(wall: begin.addingTimeInterval(seconds)), inputRate: 16_000, latency: 0)
    }

    func testOnlyDevicesThatAreThereAndTheLastChoiceStays() {
        live = makeLive()
        live.devices = [falseDevice("a"), falseDevice("b")]
        XCTAssertEqual(live.there.map(\.name), ["A", "B"])
        XCTAssertEqual(live.chosen, "a", "nobody chose yet")
        live.choose("b")
        XCTAssertEqual(live.chosen, "b")
        XCTAssertFalse(live.isOn, "a choice starts nothing")

        live = makeLive()
        live.devices = [falseDevice("a"), falseDevice("b")]
        XCTAssertEqual(live.chosen, "b", "after a new start of the app")
        isThere["b"] = false
        live.look()
        XCTAssertEqual(live.there.map(\.id), ["a"])
        XCTAssertEqual(live.chosen, "a")
        live.choose("b")
        XCTAssertEqual(live.chosen, "a", "it is not there")
        isThere["b"] = true
        live.look()
        XCTAssertEqual(live.chosen, "b", "it came back")
    }

    func testAnotherDeviceBeginsAfterTheLastWordsAndNothingIsMixed() async {
        live = makeLive()
        live.devices = [falseDevice("a"), falseDevice("b")]
        live.start(now: begin)
        for place in 0..<4 {
            live.take(sound(Double(place) / 2), from: "a", now: begin.addingTimeInterval(2))
            live.take(sound(Double(place) / 2), from: "b", now: begin.addingTimeInterval(2))
        }
        await until { shown == 4 && !calls.isEmpty }
        XCTAssertEqual(shown, 4, "only the sound of the chosen one")
        live.choose("b", now: begin.addingTimeInterval(3))
        XCTAssertFalse(live.isOn)
        await until { live.isOn && calls.count == 3 }
        XCTAssertEqual(calls, ["begin a", "end a true", "begin b"])
        XCTAssertEqual(shown, 0, "a new page of text")
        XCTAssertEqual(turns, [true, true], "no draft may take the engine between them")
        live.take(sound(10), from: "a", now: begin.addingTimeInterval(11))
        live.take(sound(10), from: "b", now: begin.addingTimeInterval(11))
        await until { shown == 1 }
        live.stop()
        await until { !live.isBusy }
        XCTAssertEqual(shown, 1)
        XCTAssertEqual(kept.mapValues { $0.joined(separator: " ").split(separator: " ").count }, ["a": 4, "b": 1])
    }

    /// Both devices can hear the same minute.
    func testADeletionOfOneDeviceLeavesTheTextOfTheOther() async {
        live = makeLive()
        live.devices = [falseDevice("a"), falseDevice("b")]
        live.start(now: begin)
        live.take(sound(0), from: "a", now: begin.addingTimeInterval(1))
        await until { shown == 1 }
        live.remove(DateInterval(start: begin, duration: 60), of: "b")
        XCTAssertEqual(shown, 1)
        live.remove(DateInterval(start: begin, duration: 60), of: "a")
        XCTAssertEqual(shown, 0)
    }

    // MARK: The glasses

    private func makeGlasses(chosen: Bool = true) async {
        if chosen { settings.set(try? JSONEncoder().encode(headset.connected[0]), forKey: Glasses.headsetKey) }
        glasses = Glasses(microphone: headset, folder: home.appendingPathComponent("parts"), settings: settings, freeSpace: { 50_000_000_000 }, askPermission: { true }, notify: { _ in })
        let quick = QuickTextMaker(engine: NoEngine(), settings: settings, sound: home.appendingPathComponent("quick-sound"), isSaving: { false })
        clips = ClipTexts(quick: quick, engine: NoEngine(), folder: home.appendingPathComponent("texts"), sound: home.appendingPathComponent("sound")) { NoFinder() }
        live = makeLive()
        // As in `AppModel.makeGlasses`.
        glasses.looked = { [clips] in clips!.take($0, in: $1) }
        glasses.sound = { [weak live] in live?.take($0, from: LiveDevice.glassesID) }
        glasses.turned = { [weak live, weak glasses] in if let glasses, !glasses.isOn { live?.ended(LiveDevice.glassesID, problem: glasses.problem) } }
        glasses.goes = { [weak live] in live?.remove(DateInterval(start: $0.start, end: max($0.start, $0.end)), of: LiveDevice.glassesID) }
        clips.running = { [weak glasses] in glasses?.running }
        await glasses.open()
        live.devices = [.pendant(isThere: { true }, isConnected: { true }, keep: { [weak self] in self?.pendantTexts.append($0) }), .glasses(glasses, clips: clips)]
    }

    func testTheGlassesAreThereWhenTheirHeadsetIsKnown() async {
        await makeGlasses(chosen: false)
        XCTAssertEqual(live.there.map(\.name), ["Pendant"])
        await makeGlasses()
        XCTAssertEqual(live.there.map(\.name), ["Pendant", "Glasses"])
        XCTAssertEqual(live.chosen, LiveDevice.pendantID)
        XCTAssertEqual(headset.begins, 0, "to show the choice uses no microphone")
    }

    func testLiveTextOfTheGlassesIsAlsoAPersonalNote() async throws {
        await makeGlasses()
        live.choose(LiveDevice.glassesID)
        live.start()
        await until { live.says.isLive && shown > 2 }
        XCTAssertEqual(live.says.title, "Live")
        XCTAssertEqual(live.says.recording, "The sound is also saved as a personal note. Stop ends both.")
        XCTAssertTrue(glasses.isForLive, "one bar for both")
        let id = try XCTUnwrap(glasses.running)
        live.stop()
        await until { !live.isBusy && !glasses.isOn && !glasses.recordings.isEmpty }
        XCTAssertEqual(live.after, "Your personal note is saved.")
        let note = try XCTUnwrap(glasses.recordings.first)
        XCTAssertEqual(note.id, id)
        XCTAssertGreaterThan(note.audio, 1)
        XCTAssertGreaterThan(shown, 2)
        XCTAssertEqual(clips.lines(of: id).map(\.text), live.lines.map(\.text), "the text is with its note")
        XCTAssertEqual(pendantTexts, [], "a Pendant recording of the same time gets none of it")
        XCTAssertEqual(headset.begins, 1)

        // A new start of the app.
        let later = ClipTexts(quick: QuickTextMaker(engine: NoEngine(), settings: settings), engine: NoEngine(), folder: home.appendingPathComponent("texts"), sound: home.appendingPathComponent("sound")) { NoFinder() }
        later.take(glasses.recordings, in: glasses.store)
        XCTAssertEqual(later.lines(of: id), clips.lines(of: id))

        await glasses.delete(note)
        XCTAssertEqual(shown, 0)
        XCTAssertEqual(clips.lines(of: id), [])
        let left = try? FileManager.default.contentsOfDirectory(atPath: home.appendingPathComponent("texts.live").path)
        XCTAssertEqual(left ?? [], [], "no text of a deleted note stays")
    }

    func testANoteThatRunsIsUsedAndGoesOnAfterStop() async throws {
        await makeGlasses()
        await glasses.press()
        await until { glasses.state == .recording }
        let id = glasses.running
        live.choose(LiveDevice.glassesID)
        live.start()
        await until { shown > 1 }
        XCTAssertEqual(live.says.recording, "Your personal note goes on after Stop.")
        XCTAssertFalse(glasses.isForLive)
        live.stop()
        await until { !live.isBusy }
        XCTAssertTrue(glasses.isOn)
        XCTAssertEqual(glasses.running, id)
        XCTAssertEqual(headset.begins, 1, "the microphone was not started again")
        XCTAssertFalse(clips.lines(of: try XCTUnwrap(id)).isEmpty)
    }

    /// Two times "Go live" during one note of the person.
    func testTheTextOfAnEarlierSessionStaysWithTheNote() async throws {
        await makeGlasses()
        await glasses.press()
        await until { glasses.state == .recording }
        let id = try XCTUnwrap(glasses.running)
        live.choose(LiveDevice.glassesID)
        live.start()
        await until { shown > 1 }
        live.stop()
        await until { !live.isBusy }
        let first = clips.lines(of: id)
        XCTAssertFalse(first.isEmpty)
        live.start()
        await until { shown > 1 }
        live.stop()
        await until { !live.isBusy }
        let all = clips.lines(of: id)
        XCTAssertEqual(Array(all.prefix(first.count)), first)
        XCTAssertEqual(all.count, first.count + live.lines.filter { !$0.isGap }.count)
    }

    /// The iPhone is locked, and the note ends by itself. The sound that waits gets its text at the return.
    func testANoteThatEndsAwayFromTheScreenKeepsItsWaitingSound() async throws {
        await makeGlasses()
        live.choose(LiveDevice.glassesID)
        live.start()
        await until { shown > 0 }
        live.activeChanged(false)
        try await Task.sleep(for: .milliseconds(100))
        let before = shown
        try await Task.sleep(for: .milliseconds(1_600))
        await glasses.stop()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(shown, before, "the engine rests")
        XCTAssertTrue(live.isOn)
        live.activeChanged(true)
        XCTAssertFalse(live.isOn)
        await until { !live.isBusy }
        XCTAssertGreaterThanOrEqual(shown, before + 3)
        XCTAssertEqual(clips.lines(of: try XCTUnwrap(glasses.liveNote)).map(\.text), live.lines.map(\.text))
    }

    /// Less than half a second waits for its chunk at Stop.
    func testTheLastWordBeforeStopHasItsText() async {
        live = makeLive()
        live.devices = [falseDevice("a")]
        live.start(now: begin)
        live.take(SoundBuffer(samples: Array(repeating: 0.1, count: 4_800), start: SoundTime(wall: begin), inputRate: 16_000, latency: 0), from: "a", now: begin.addingTimeInterval(1))
        live.stop(now: begin.addingTimeInterval(1))
        await until { !live.isBusy }
        XCTAssertEqual(shown, 1)
    }

    func testTheEndOfTheNoteEndsTheLiveText() async {
        await makeGlasses()
        await glasses.press()
        await until { glasses.state == .recording }
        live.choose(LiveDevice.glassesID)
        live.start()
        await until { shown > 0 }
        await glasses.stop()
        await until { !live.isBusy }
        XCTAssertFalse(live.isBusy)
        XCTAssertNil(live.problem)
        XCTAssertGreaterThan(shown, 0)
    }

    func testThePageSaysWhyTheGlassesDoNotStart() async {
        await makeGlasses()
        await glasses.press()
        await until { glasses.seconds > 0 }
        await glasses.stop()
        headset.connected = []
        live.choose(LiveDevice.glassesID)
        live.start()
        await until { !live.isBusy }
        XCTAssertEqual(live.after, "", "the note before has nothing to do with this")
        XCTAssertEqual(live.problem, "Connect your glasses in Settings > Bluetooth, and put them on.")
        // Another headset is there. The page cannot ask which one, and it must not take it.
        headset.connected = [Headset(id: "car", name: "Car")]
        live.start()
        await until { !live.isBusy }
        XCTAssertEqual(live.problem, "Connect your glasses in Settings > Bluetooth, and put them on.")
        XCTAssertNil(glasses.choices)
        XCTAssertFalse(glasses.isOn)
        XCTAssertEqual(headset.begins, 1, "only for the note before")
    }

    func testTheWordsOfTheGlasses() async {
        await makeGlasses()
        headset.level = 0
        live.choose(LiveDevice.glassesID)
        live.start()
        await until { glasses.state == .recording }
        XCTAssertEqual(glasses.liveSays.title, "Live")
        await until { glasses.isSilent }
        XCTAssertEqual(glasses.liveSays.title, "No sound from the glasses")
        XCTAssertFalse(glasses.liveSays.isLive)
        headset.connected = []
        headset.input = "iPhone"
        headset.onEvent?(.inputsChanged)
        XCTAssertEqual(glasses.liveSays.title, "Paused: the glasses are not connected")
        XCTAssertTrue(live.isOn, "it goes on when they are back")
    }

    /// The pages of the Pendant are stored as always while the glasses are chosen, and none of them gives text.
    func testPagesOfThePendantDoNotReachTheTextOfTheGlasses() async throws {
        await makeGlasses()
        headset.level = 0.3
        live.choose(LiveDevice.glassesID)
        live.start()
        let page = PendantPageIdentity(deviceID: "test", sessionID: "1", runID: "2", sequence: 0, pageIndex: 0), now = Date.now
        live.take(.chunk(LiveChunk(number: 900, previous: 899, start: now.addingTimeInterval(-1.5), samples: 24_000, packets: Array(repeating: Data([0xF8]), count: 75))), of: page, now: now)
        await until { shown > 2 }
        XCTAssertGreaterThan(shown, 2, "the high number of the page would stop the sound of the glasses")
        live.stop()
        await until { !live.isBusy }
        XCTAssertEqual(pendantTexts, [])
    }
}
