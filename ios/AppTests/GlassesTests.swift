import AVFAudio
import Foundation
import XCTest
@testable import Pendant
@testable import PendantKit

@MainActor
final class GlassesTests: XCTestCase {
    /// No microphone is used: the sound is made here.
    private final class FalseMicrophone: MicrophoneInput {
        struct Refused: Error {}
        var onSound: (@Sendable (SoundBuffer, String?) -> Void)?
        var onEvent: ((MicrophoneEvent) -> Void)?
        var connected = [Headset(id: "one", name: "Ray-Ban Meta"), Headset(id: "two", name: "Car")]
        var input: String?
        var refuses = false
        func headsets() throws -> [Headset] { connected }
        func begin(_ id: String?) throws {
            if refuses { throw Refused() }
            input = id ?? "iPhone"
            sending?.cancel()
            sending = Task { [weak self] in
                while !Task.isCancelled {
                    self?.onSound?(SoundBuffer(samples: Array(repeating: 0.1, count: 160), start: GlassesClock.now, inputRate: 16_000, latency: 0), self?.input)
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }
        }
        private var sending: Task<Void, Never>?
        func end() { (input, sending) = (nil, { sending?.cancel(); return nil }()) }
        func play(_ seconds: Int) {
            let now = GlassesClock.now
            for place in 0..<seconds * 10 {
                onSound?(SoundBuffer(samples: (0..<1_600).map { 0.3 * sin(Float($0) / 5) }, start: now.adding(Double(place) / 10), inputRate: 16_000, latency: 0), input)
            }
        }
    }

    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("glasses-\(UUID().uuidString)", isDirectory: true)
    private let settings = UserDefaults(suiteName: "GlassesTests")!
    private let microphone = FalseMicrophone()
    private var isAllowed = true
    private var notices: [GlassesNotice] = []
    private final class Space: @unchecked Sendable { var bytes: Int64 = 50_000_000_000 }
    private let space = Space()

    override func setUp() async throws { settings.removePersistentDomain(forName: "GlassesTests") }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    private func make() async -> Glasses {
        let glasses = Glasses(microphone: microphone, folder: folder, settings: settings, freeSpace: { [space] in space.bytes }, askPermission: { self.isAllowed }, notify: { self.notices.append($0) })
        await glasses.open()
        return glasses
    }
    private func until(_ what: () -> Bool) async { for _ in 0..<200 where !what() { try? await Task.sleep(for: .milliseconds(20)) } }

    func testTheTextOfEachState() {
        XCTAssertEqual(Glasses.text(.starting, isSilent: false), "Connecting to the glasses")
        XCTAssertEqual(Glasses.text(.recording, isSilent: false), "Recording a personal note")
        XCTAssertEqual(Glasses.text(.recording, isSilent: true), "No sound from the glasses")
        XCTAssertEqual(Glasses.text(.recording, isSilent: true, wasHeard: true), "Nothing heard for some seconds")
        XCTAssertEqual(Glasses.text(.paused(.notConnected), isSilent: false), "Paused: the glasses are not connected")
        XCTAssertEqual(Glasses.text(.paused(.interrupted), isSilent: false), "Paused: a call or another app has the microphone")
        XCTAssertEqual(Glasses.text(.paused(.needsTheApp), isSilent: false), "Paused: open Chinwaggle to go on")
    }

    func testTheFirstPressAsksWhichHeadsetAndTheSecondDoesNot() async {
        let glasses = await make()
        await glasses.press()
        XCTAssertEqual(glasses.choices?.map(\.name), ["Ray-Ban Meta", "Car"])
        XCTAssertFalse(glasses.isOn)
        glasses.choose(microphone.connected[0])
        XCTAssertNil(glasses.choices)
        await until { glasses.state == .recording }
        XCTAssertEqual(glasses.state, .recording)
        await glasses.stop()
        let later = await make()
        await later.press()
        XCTAssertNil(later.choices)
        await until { later.state == .recording }
        XCTAssertTrue(later.isOn)
        await later.stop()
    }

    func testAnUnknownHeadsetIsAskedAgain() async {
        let glasses = await make()
        await glasses.press()
        glasses.choose(microphone.connected[0])
        await glasses.stop()
        microphone.connected = [Headset(id: "new", name: "Ray-Ban Meta")]
        await glasses.press()
        XCTAssertEqual(glasses.choices?.map(\.id), ["new"])
        XCTAssertFalse(glasses.isOn)
    }

    func testNoHeadset() async {
        microphone.connected = []
        let glasses = await make()
        await glasses.press()
        XCTAssertNil(glasses.choices)
        XCTAssertEqual(glasses.problem, "Connect your glasses in Settings > Bluetooth, and put them on.")
    }

    func testNoPermissionSaysWhereToAllowIt() async {
        isAllowed = false
        let glasses = await make()
        await glasses.press()
        XCTAssertNil(glasses.choices)
        XCTAssertEqual(glasses.problem, "The app may not use the microphone. Allow it in Settings > Apps > Chinwaggle > Microphone.")
    }

    /// Before the first unlock of the iPhone, no file can be written.
    func testNothingStartsBeforeTheFilesAreOpen() async {
        let glasses = Glasses(microphone: microphone, folder: folder, settings: settings, askPermission: { true }, notify: { _ in })
        await glasses.press()
        XCTAssertNil(glasses.choices)
        XCTAssertFalse(glasses.isOn)
    }

    private func record(_ glasses: Glasses, seconds: Int) async {
        await glasses.press()
        if glasses.choices != nil { glasses.choose(microphone.connected[0]) }
        await until { glasses.state == .recording }
        microphone.play(seconds)
        await glasses.stop()
        await until { !glasses.recordings.isEmpty }
    }

    func testARecordingIsInTheListAndCanBeExportedAndDeleted() async throws {
        let glasses = await make()
        await record(glasses, seconds: 7)
        let one = try XCTUnwrap(glasses.recordings.first)
        XCTAssertEqual(one.audio, 7, accuracy: 0.5)
        let file = try await glasses.wav(one)
        XCTAssertEqual(Double(try AVAudioFile(forReading: file).length), one.audio * 16_000, accuracy: 1)
        await glasses.delete(one)
        XCTAssertEqual(glasses.recordings, [])
        XCTAssertEqual(SoundPartStore(folder: folder).recordings(), [])
    }

    /// The person can be in a search or on the page of a recording, where the text beside the button does not show.
    func testAFailedDeletionOrShareTellsThePersonOnEachScreen() async throws {
        let glasses = await make()
        await record(glasses, seconds: 6)
        let one = try XCTUnwrap(glasses.recordings.first)
        space.bytes = 150_000_000
        await glasses.share(one, playing: nil) { false }
        XCTAssertNil(glasses.shared)
        XCTAssertNil(glasses.failure)
        await glasses.share(one, playing: nil) { true }
        XCTAssertEqual(glasses.failure, "The iPhone has not enough free space to play this now.")
        XCTAssertNil(glasses.shared)
        XCTAssertNil(glasses.preparing)
        glasses.failure = nil
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        await glasses.delete(one)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        XCTAssertEqual(glasses.failure, "The recording could not be deleted. Try again.")
        XCTAssertNil(glasses.problem)
        XCTAssertEqual(glasses.recordings, [one])
    }

    /// The Mac would bring it back.
    func testWithoutTheMarkOfADeletionTheSoundStays() async throws {
        let glasses = await make()
        await record(glasses, seconds: 1)
        let one = try XCTUnwrap(glasses.recordings.first)
        glasses.willDelete = { _ in throw CocoaError(.fileWriteOutOfSpace) }
        await glasses.delete(one)
        XCTAssertEqual(glasses.recordings.map(\.id), [one.id])
        XCTAssertNotNil(glasses.failure)
        glasses.willDelete = { [store = glasses.store] in XCTAssertFalse(store.files(of: $0).isEmpty, "the mark comes first") }
        await glasses.delete(one)
        XCTAssertEqual(glasses.recordings, [])
    }

    func testADeletionOnTheMacNeverTakesTheRecordingThatRuns() async throws {
        let glasses = await make()
        await record(glasses, seconds: 1)
        let old = try XCTUnwrap(glasses.recordings.first)
        await glasses.press()
        await until { glasses.state == .recording }
        microphone.play(6)
        await until { glasses.running.map { !glasses.store.files(of: $0).isEmpty } ?? false }
        let running = try XCTUnwrap(glasses.running)
        await glasses.deletedOnTheMac([old.id, running, UUID()])
        XCTAssertEqual(glasses.recordings, [])
        XCTAssertFalse(glasses.store.files(of: running).isEmpty)
        await glasses.stop()
        await until { !glasses.recordings.isEmpty }
        XCTAssertEqual(glasses.recordings.map(\.id), [running])
    }

    func testARecordingThatCannotBeReadIsNotSilentlyMissing() async throws {
        let glasses = await make()
        await record(glasses, seconds: 6)
        XCTAssertEqual(glasses.unreadable, 0)
        let bad = folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: bad, withIntermediateDirectories: true)
        let empty = await make()
        XCTAssertEqual(empty.unreadable, 0, "a folder without a part is no recording")
        try Data("damaged".utf8).write(to: bad.appendingPathComponent("00000000.part"))
        let later = await make()
        XCTAssertEqual(later.unreadable, 1)
        XCTAssertEqual(later.recordings.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: bad.appendingPathComponent("00000000.part").path))
    }

    /// The app was killed. The store has parts and no end.
    func testAnOpenRecordingIsClosedAtTheStart() async throws {
        let id = UUID(), writer = try SoundPartWriter(recording: id) { [folder] in try SoundPartStore(folder: folder).save($0) }
        try writer.add(SoundBuffer(samples: Array(repeating: 0.1, count: 80_000), start: GlassesClock.now, inputRate: 16_000, latency: 0))
        XCTAssertEqual(SoundPartStore(folder: folder).recordings().first?.isClosed, false)
        let glasses = await make()
        XCTAssertEqual(glasses.recordings.map(\.id), [id])
        XCTAssertEqual(glasses.recordings.first?.isClosed, true)
    }

    func testThePlayerDoesNotPlayDuringARecording() async throws {
        let player = Player()
        player.block = { "Stop the personal note first." }
        var asked = 0
        player.play("x", title: "x") { asked += 1; throw PlayerProblem(text: "no") }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(asked, 0)
        XCTAssertNil(player.id)
        XCTAssertEqual(player.problem, "Stop the personal note first.")
    }

    func testTheNotifications() async {
        let glasses = await make()
        await glasses.press()
        glasses.choose(microphone.connected[0])
        await until { glasses.state == .recording }
        XCTAssertEqual(notices, [.none, .none], "at the opening, and at the start")
        microphone.onEvent?(.interrupted)
        XCTAssertEqual(notices.last, .endsAfterPause)
        microphone.refuses = true
        microphone.onEvent?(.interruptionEnded)
        XCTAssertEqual(notices.last, .needsTheApp)
        microphone.refuses = false
        glasses.appOpened()
        await until { glasses.state == .recording }
        XCTAssertEqual(notices.last, GlassesNotice.none, "the message is taken back")
        await glasses.stop()
        XCTAssertEqual(notices.last, GlassesNotice.none)
    }

    /// The iPhone can be in a pocket, and nobody sees the screen.
    func testAnEndThatNobodyAskedForGivesAMessage() async {
        let glasses = await make()
        await glasses.press()
        glasses.choose(microphone.connected[0])
        await until { glasses.state == .recording }
        space.bytes = 900_000_000
        for _ in 0..<400 where glasses.isOn { try? await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(notices.last, .ended(.noSpace))
        XCTAssertEqual(GlassesNotice.ended(.noSpace).text, Glasses.text(.noSpace))
        XCTAssertEqual(GlassesNotice.needsTheApp.text, "Your personal note stopped. Open Chinwaggle to go on.")
        XCTAssertEqual(GlassesNotice.endsAfterPause.text, "Your personal note ended after a pause of 10 minutes. The sound before it is saved.")
    }

    /// The recording ends below 1 GB. What it saved must still play.
    func testItPlaysAfterAnEndForNoSpace() async throws {
        let glasses = await make()
        await record(glasses, seconds: 6)
        space.bytes = 900_000_000
        _ = try await glasses.wav(XCTUnwrap(glasses.recordings.first))
        space.bytes = 150_000_000
        await glasses.delete(try XCTUnwrap(glasses.recordings.first))
        space.bytes = 50_000_000_000
        await record(glasses, seconds: 6)
        space.bytes = 150_000_000
        do {
            _ = try await glasses.wav(XCTUnwrap(glasses.recordings.first))
            XCTFail("the iPhone needs the rest")
        } catch { XCTAssertTrue(error is PlayerProblem) }
    }

    /// The log must show why the route changed, and never which headset it is.
    func testTheLogOfARouteChange() {
        XCTAssertEqual(GlassesMicrophone.route(reason: 2, input: "BluetoothHFP", isChosen: true, headsets: 1), "microphone: route change reason=2 input=BluetoothHFP chosen=yes headsets=1")
        XCTAssertEqual(GlassesMicrophone.route(reason: nil, input: nil, isChosen: false, headsets: 0), "microphone: inputs changed input=none chosen=no headsets=0")
    }

    func testTheRateCanChangeInTheTap() throws {
        let tap = TapConverter()
        let samples = try [8_000.0, 16_000, 48_000].flatMap { rate in try (0..<10).flatMap { _ in tap.convert(try buffer(rate: rate, channels: 1, seconds: 0.1)) } }
        XCTAssertEqual(Double(samples.count), 48_000, accuracy: 1_500) // the converter holds up to 32 ms
    }

    func testSharedFileNameHasTheTime() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Kolkata"))
        let start = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 27, hour: 9, minute: 5, second: 7))).addingTimeInterval(0.25)
        XCTAssertEqual(Glasses.fileName(start, zone: calendar.timeZone), "Glasses 2026-12-27 09.05.07.250.wav")
    }

    func testTheUploadQueueAndTheVaultDoNotSeeTheGlasses() {
        XCTAssertFalse(Storage.glasses.path.hasPrefix(Storage.library.path + "/"))
        XCTAssertTrue(Storage.glasses.path.hasPrefix(Storage.notes.path + "/"), "this folder is not in the iCloud backup")
        XCTAssertNotEqual(Storage.glasses, Storage.bundles)
    }

    // MARK: The change to 16 kHz

    private func buffer(rate: Double, channels: UInt32, seconds: Double) throws -> AVAudioPCMBuffer {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: channels))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(rate * seconds)))
        buffer.frameLength = buffer.frameCapacity
        for channel in 0..<Int(channels) {
            for place in 0..<Int(buffer.frameLength) { buffer.floatChannelData![channel][place] = 0.5 * sin(2 * .pi * 440 * Float(place) / Float(rate)) }
        }
        return buffer
    }

    func testEachRateBecomes16Kilohertz() throws {
        for (rate, channels) in [(8_000.0, UInt32(1)), (16_000, 1), (24_000, 1), (48_000, 2)] {
            let source = try buffer(rate: rate, channels: channels, seconds: 0.1)
            let converter = try XCTUnwrap(SoundConverter(from: source.format))
            let samples = (0..<20).flatMap { _ in converter.convert(source) }
            XCTAssertEqual(Double(samples.count), 32_000, accuracy: 400, "\(rate)")
            let power = samples[8_000..<24_000].reduce(0) { $0 + $1 * $1 } / 16_000
            XCTAssertEqual(power, 0.125, accuracy: 0.02, "\(rate)")
        }
    }

    func testTheTimeOfASampleComesFromItsHostTime() {
        let host = mach_absolute_time() - AVAudioTime.hostTime(forSeconds: 2)
        XCTAssertEqual(GlassesClock.time(ofHost: host).seconds(since: GlassesClock.now), -2, accuracy: 0.05)
        XCTAssertEqual(GlassesClock.time(ofHost: host).wall.timeIntervalSinceNow, -2, accuracy: 0.05)
    }
}
