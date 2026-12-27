import AVFAudio
import Domain
import XCTest
@testable import PendantKit

/// A made-up sentence, spoken by the Mac.
enum MadeUpSpeech {
    static func say(at rate: Int) throws -> [Float] {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("say-\(UUID().uuidString).wav"), say = Process()
        defer { try? FileManager.default.removeItem(at: file) }
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-o", file.path, "--data-format=LEI16@\(rate)", "This is a made up sentence for the sound check. We talk about the weather and about lunch."]
        try say.run()
        say.waitUntilExit()
        guard say.terminationStatus == 0, let sound = try? AVAudioFile(forReading: file), sound.length > rate * 3 else { throw XCTSkip("this Mac has no voice") }
        return try samples(of: sound)
    }

    static func samples(of sound: AVAudioFile) throws -> [Float] {
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: sound.processingFormat, frameCapacity: AVAudioFrameCount(sound.length)))
        try sound.read(into: buffer)
        return Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
    }
}

/// The way of the sound: tap, converter, gate, writer, encoder, store, export.
@MainActor
final class SoundPathTests: XCTestCase {
    private func buffer(_ samples: [Float], rate: Int, channels: Int = 1, silentChannel: Int? = nil, isWhole: Bool = false) throws -> AVAudioPCMBuffer {
        let layout = try XCTUnwrap(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels)))
        let format = AVAudioFormat(commonFormat: isWhole ? .pcmFormatInt16 : .pcmFormatFloat32, sampleRate: Double(rate), interleaved: false, channelLayout: layout)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)))
        buffer.frameLength = buffer.frameCapacity
        for channel in 0..<channels {
            for (place, sample) in samples.enumerated() {
                let value = channel == silentChannel ? 0 : sample
                if isWhole { buffer.int16ChannelData![channel][place] = Int16(value * 32_767) } else { buffer.floatChannelData![channel][place] = value }
            }
        }
        return buffer
    }
    private func meter(_ samples: [Float], rate: Int = 16_000) -> SoundMeter {
        var meter = SoundMeter(rate: rate)
        meter.add(samples)
        return meter
    }

    func testSpeechComesThroughTheWholeWay() async throws {
        for rate in [8_000, 16_000, 24_000, 48_000] {
            let sentence = try MadeUpSpeech.say(at: rate)
            for loud in [Float(1), 0.03] {
                let name = "\(rate) \(loud)", folder = FileManager.default.temporaryDirectory.appendingPathComponent("path-\(UUID().uuidString)", isDirectory: true)
                defer { try? FileManager.default.removeItem(at: folder) }
                let microphone = FalseMicrophone(), store = SoundPartStore(folder: folder.appendingPathComponent("parts"))
                let recorder = MicrophoneRecorder(input: microphone, store: store, freeSpace: { 50_000_000_000 }, clock: { [clock = microphone.clock] in clock.now })
                let source = sentence.map { $0 * loud }, tap = TapConverter(), first = InputMeter(), size = rate / 10
                recorder.start("glasses")
                recorder.tick()
                for from in stride(from: 0, to: source.count, by: size) {
                    let piece = try buffer(Array(source[from..<min(from + size, source.count)]), rate: rate)
                    first.add(piece, from: "port=BluetoothHFP")
                    microphone.onSound?(SoundBuffer(samples: tap.convert(piece), start: microphone.clock.now, inputRate: Double(rate), latency: 0), "glasses")
                    microphone.clock.go(0.1)
                }
                await recorder.saved()
                recorder.tick()
                XCTAssertEqual(recorder.state, .recording, name)
                await recorder.stop()
                let recording = try XCTUnwrap(store.recordings().first), file = try store.export(recording.id, to: folder, name: "a.wav")
                let end = try MadeUpSpeech.samples(of: AVAudioFile(forReading: file)), before = meter(source, rate: rate), after = meter(end)
                XCTAssertEqual(after.seconds, before.seconds, accuracy: 0.1, name)
                XCTAssertEqual(after.average, before.average, accuracy: 1.5, name)
                XCTAssertEqual(after.low, before.low, accuracy: 1.5, name)
                XCTAssertEqual(after.loudest, before.loudest, accuracy: 3, name)
                let finder = try AppleSpeechFinder()
                try finder.add(end)
                XCTAssertGreaterThan(try finder.finish(), 3, name)
                XCTAssertTrue(first.lines().first?.contains("low-db=\(Int(before.low.rounded()))") == true, "\(name) \(first.lines())")
            }
        }
    }

    // MARK: What the microphone gave, for the log

    func testEachFormatAndChannelHasItsLine() throws {
        let one = InputMeter(), sound = MadeUpSound.sine(16_000)
        one.add(try buffer(sound, rate: 16_000), from: "port=BluetoothHFP mode=Default")
        one.add(try buffer(sound, rate: 16_000), from: "port=BluetoothHFP mode=Default")
        one.add(try buffer(sound, rate: 8_000, channels: 2, silentChannel: 0, isWhole: true), from: "port=BluetoothHFP mode=Default")
        let lines = one.lines()
        XCTAssertEqual(lines.count, 3)
        XCTAssertTrue(lines[0].hasPrefix("rate=16000 channels=1 format=float32 channel=1 port=BluetoothHFP mode=Default seconds=2 peak-db=-8 average-db=-11 "), lines[0])
        XCTAssertTrue(lines[1].hasPrefix("rate=8000 channels=2 format=int16 channel=1 port=BluetoothHFP mode=Default seconds=2 peak-db=-100 "), lines[1])
        XCTAssertTrue(lines[1].contains("zero-percent=100"), lines[1])
        XCTAssertTrue(lines[2].hasPrefix("rate=8000 channels=2 format=int16 channel=2 port=BluetoothHFP mode=Default seconds=2 peak-db=-8 average-db=-11 "), lines[2])
    }

    /// The call mode of iOS can give more channels than two. The first one is the voice.
    func testManyChannelsGiveTheFirst() throws {
        let tap = TapConverter(), sound = MadeUpSound.sine(16_000)
        let samples = try (0..<3).flatMap { _ in tap.convert(try buffer(sound, rate: 16_000, channels: 5)) }
        XCTAssertEqual(meter(samples).average, meter(sound).average, accuracy: 0.5)
    }
}
