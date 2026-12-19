import Foundation
import XCTest
@testable import PendantKit

final class WhisperLanguageDetectorTests: XCTestCase {
    func testParsesWhisperDetectionLine() {
        let output = "whisper_init...\nwhisper_full_with_state: auto-detected language: sv (p = 0.918846)\n"
        XCTAssertEqual(WhisperLanguageDetector.parseDetection(output), .init(code: "sv", probability: 0.918846))
        XCTAssertNil(WhisperLanguageDetector.parseDetection("nothing here"))
    }

    func testOnlyAConfidentLanguageIsUsed() {
        func pick(_ code: String, _ p: Double) -> String? { WhisperLanguageDetector.choose(from: .init(code: code, probability: p)) }
        XCTAssertEqual(pick("sv", 0.92), "sv")
        XCTAssertEqual(pick("en", 0.61), "en")
        XCTAssertEqual(pick("ru", 0.99), "ru", "any language whisper knows")
        XCTAssertNil(pick("en", 0.49), "an unsure answer is no better than whisper's own guess")
        XCTAssertNil(WhisperLanguageDetector.choose(from: nil))
    }

    func testSampleTakesTheLoudestStretchesInTimeOrder() throws {
        let rate = 16_000
        let blockSamples = rate * 5
        // 20 blocks of 5 s: quiet everywhere except blocks 3, 7, 11 and 15, which are loud, and 18, which is medium.
        var pcm = Data()
        for block in 0..<20 {
            let amplitude: Int16 = [3, 7, 11, 15].contains(block) ? 8_000 : (block == 18 ? 3_000 : 50)
            for i in 0..<blockSamples { pcm.append(contentsOf: withUnsafeBytes(of: (i % 2 == 0 ? amplitude : -amplitude).littleEndian) { Array($0) }) }
        }
        let dir = FileManager.default.temporaryDirectory
        let input = dir.appendingPathComponent("detector-in-\(UUID().uuidString).wav")
        let output = dir.appendingPathComponent("detector-out-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: input); try? FileManager.default.removeItem(at: output) }
        try WhisperLanguageDetector.wavFile(pcm16: pcm, sampleRate: rate).write(to: input)

        XCTAssertTrue(try WhisperLanguageDetector.writeSpeechSample(from: input, to: output, blocks: 5))
        let written = try Data(contentsOf: output)
        let layout = try XCTUnwrap(WhisperLanguageDetector.pcm16Layout(of: written))
        XCTAssertEqual(layout.sampleCount, 5 * blockSamples)
        XCTAssertEqual(layout.sampleRate, rate)
        // The five loudest blocks in time order: 3, 7, 11, 15, 18 (the medium one fills the fifth place).
        let first = written.withUnsafeBytes { Int16(littleEndian: $0.baseAddress!.advanced(by: layout.dataOffset).assumingMemoryBound(to: Int16.self).pointee) }
        XCTAssertEqual(first, 8_000)
        let last = written.withUnsafeBytes { Int16(littleEndian: $0.baseAddress!.advanced(by: layout.dataOffset + 4 * blockSamples * 2).assumingMemoryBound(to: Int16.self).pointee) }
        XCTAssertEqual(last, 3_000)
    }

    func testShortOrSilentAudioIsLeftToWhisper() throws {
        let rate = 16_000
        let dir = FileManager.default.temporaryDirectory
        let input = dir.appendingPathComponent("detector-short-\(UUID().uuidString).wav")
        let output = dir.appendingPathComponent("detector-out-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: input); try? FileManager.default.removeItem(at: output) }
        try WhisperLanguageDetector.wavFile(pcm16: Data(count: rate * 2 * 20), sampleRate: rate).write(to: input)
        XCTAssertFalse(try WhisperLanguageDetector.writeSpeechSample(from: input, to: output))
        try WhisperLanguageDetector.wavFile(pcm16: Data(count: rate * 2 * 300), sampleRate: rate).write(to: input)
        XCTAssertFalse(try WhisperLanguageDetector.writeSpeechSample(from: input, to: output), "silence has no language")
    }

    // MARK: Clips under 60 seconds

    private func tone(seconds: Int, rate: Int, loud: Range<Int>, amplitude: Int16 = 8_000) -> Data {
        var pcm = Data()
        for second in 0..<seconds {
            let value: Int16 = loud.contains(second) ? amplitude : 20
            for i in 0..<rate { pcm.append(contentsOf: withUnsafeBytes(of: (i % 2 == 0 ? value : -value).littleEndian) { Array($0) }) }
        }
        return pcm
    }

    private func sample(of pcm: Data, rate: Int = 16_000, blocks: Int = 6) throws -> (written: Bool, samples: [Int16]) {
        let dir = FileManager.default.temporaryDirectory
        let input = dir.appendingPathComponent("detector-in-\(UUID().uuidString).wav")
        let output = dir.appendingPathComponent("detector-out-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: input); try? FileManager.default.removeItem(at: output) }
        try WhisperLanguageDetector.wavFile(pcm16: pcm, sampleRate: rate).write(to: input)
        let written = try WhisperLanguageDetector.writeSpeechSample(from: input, to: output, blocks: blocks)
        guard written else { return (false, []) }
        let data = try Data(contentsOf: output)
        let layout = try XCTUnwrap(WhisperLanguageDetector.pcm16Layout(of: data))
        let samples = data.withUnsafeBytes { raw in
            (0..<layout.sampleCount).map { Int16(littleEndian: raw.baseAddress!.advanced(by: layout.dataOffset).assumingMemoryBound(to: Int16.self)[$0]) }
        }
        return (true, samples)
    }

    func testA43SecondClipWithSpeechAfterQuietGivesASampleOfMostlyTheLoudPart() throws {
        // 8 whole blocks of 5 s; the loud part (30 s to 40 s) is blocks 6 and 7. Half of 8 is 4 blocks.
        let result = try sample(of: tone(seconds: 43, rate: 16_000, loud: 30..<40))
        XCTAssertTrue(result.written)
        XCTAssertEqual(result.samples.count, 4 * 5 * 16_000)
        // The loud part is all of it that exists (2 of the 4 blocks), and it is the whole second half of the sample.
        let loud = result.samples.filter { abs($0) > 1_000 }.count
        XCTAssertEqual(loud, 2 * 5 * 16_000, "both loud blocks are in the sample")
        XCTAssertTrue(result.samples.suffix(2 * 5 * 16_000).allSatisfy { abs($0) > 1_000 })
    }

    func testA12SecondClipWithSpeechGivesOneBlock() throws {
        let result = try sample(of: tone(seconds: 12, rate: 16_000, loud: 4..<9))
        XCTAssertTrue(result.written)
        XCTAssertEqual(result.samples.count, 5 * 16_000, "two whole blocks give max(1, 2 / 2) = 1")
    }

    func testAClipWithNoWholeBlockOrNoSoundStillGivesNoSample() throws {
        XCTAssertFalse(try sample(of: tone(seconds: 4, rate: 16_000, loud: 0..<4)).written, "no whole 5-second block")
        XCTAssertFalse(try sample(of: Data(count: 16_000 * 2 * 43)).written, "silence")
    }

    func testAClipOfSixtySecondsOrMoreGivesTheSameSampleAsBefore() throws {
        // 60 s = 12 blocks = blocks * 2: the six loudest blocks, not half of 12 chosen differently.
        let result = try sample(of: tone(seconds: 60, rate: 16_000, loud: 10..<40))
        XCTAssertEqual(result.samples.count, 6 * 5 * 16_000)
        XCTAssertEqual(result.samples.filter { abs($0) > 1_000 }.count, result.samples.count)
    }

    func testA75SecondClipGivesSixBlocks() throws {
        // 15 whole blocks: half of them would be 7.
        let result = try sample(of: tone(seconds: 75, rate: 16_000, loud: 10..<40))
        XCTAssertEqual(result.samples.count, 6 * 5 * 16_000)
        XCTAssertEqual(result.samples.filter { abs($0) > 1_000 }.count, result.samples.count)
    }
}
