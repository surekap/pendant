import AVFAudio
import Domain
import XCTest
@testable import PendantKit

final class SoundCheckTests: XCTestCase {
    private func meter(_ parts: [Float]...) -> SoundMeter {
        var meter = SoundMeter()
        // In pieces that do not fit the seconds.
        for sound in parts { for from in stride(from: 0, to: sound.count, by: 1_234) { meter.add(Array(sound[from..<min(from + 1_234, sound.count)])) } }
        return meter
    }
    private func zeros(_ seconds: Int) -> [Float] { Array(repeating: 0, count: seconds * 16_000) }
    private func sine(_ seconds: Int, decibels: Double) -> [Float] {
        let loud = Float(pow(10, decibels / 20) * 2.0.squareRoot())
        return (0..<seconds * 16_000).map { loud * sin(2 * .pi * 440 * Float($0) / 16_000) }
    }
    private func check(_ meter: SoundMeter, speech: TimeInterval?) -> SoundCheck { SoundCheck(meter, speech: speech) }

    func testTheLevels() {
        let one = meter(sine(2, decibels: -20), zeros(3))
        XCTAssertEqual(one.seconds, 5, accuracy: 0.001)
        XCTAssertEqual(one.peak, -17, accuracy: 0.1)
        XCTAssertEqual(one.loudest, -20, accuracy: 0.1)
        XCTAssertEqual(one.average, -24, accuracy: 0.1)
        XCTAssertEqual(one.silent, 3, accuracy: 0.11)
    }

    func testNothingAndZerosHaveNumbers() {
        for one in [SoundMeter(), meter(zeros(2))] {
            XCTAssertEqual([one.peak, one.average, one.loudest], [-100, -100, -100])
        }
    }

    func testASoundShorterThanASecondHasALevel() {
        XCTAssertEqual(meter(Array(sine(1, decibels: -20).prefix(4_000))).loudest, -20, accuracy: 0.2)
    }

    func testWhatTheCheckSays() {
        let loud = meter(sine(3, decibels: -20)), quiet = meter(sine(3, decibels: -56)), nothing = meter(sine(3, decibels: -70))
        XCTAssertEqual(check(loud, speech: 2).result, .speech)
        XCTAssertEqual(check(loud, speech: 0).result, .noSpeech, "loud noise is not speech")
        XCTAssertEqual(check(loud, speech: 1).result, .noSpeech, "one second can be a mistake")
        XCTAssertEqual(check(loud, speech: nil).result, .unknown)
        XCTAssertEqual(check(quiet, speech: 0).result, .quiet)
        XCTAssertEqual(check(quiet, speech: nil).result, .quiet)
        XCTAssertEqual(check(quiet, speech: 2).result, .quietSpeech)
        XCTAssertEqual(check(nothing, speech: 2).result, .nothing)
        XCTAssertEqual(check(meter(zeros(3)), speech: 0).result, .nothing)
    }

    /// One short word in a long silence is still sound.
    func testAShortSoundInALongSilence() {
        XCTAssertEqual(check(meter(zeros(60), sine(1, decibels: -25), zeros(60)), speech: 0).result, .noSpeech)
    }

    // MARK: The first clip of the real glasses: almost nothing, with short clicks

    /// Zeros, and here and there the smallest step of 16 bits. `clicks`: 4 ms long, 3 each second, at 4 kHz.
    private func empty(_ seconds: Int, clicks: Bool) -> [Float] {
        var sound = (0..<seconds * 16_000).map { $0 % 3 == 0 ? Float(0) : ($0 % 2 == 0 ? 1 : -1) / 32_768 }
        guard clicks else { return sound }
        for at in stride(from: 2_000, to: sound.count - 64, by: 5_333) { for place in 0..<64 { sound[at + place] = 0.05 * sin(.pi / 2 * Float(place) + 0.5) } }
        return sound
    }

    func testClicksAreNoSound() throws {
        let one = meter(empty(20, clicks: true))
        XCTAssertGreaterThan(one.peak, -30)
        XCTAssertLessThan(one.loudest, -65)
        XCTAssertEqual(one.silent, 20, accuracy: 0.11)
        let speech = try speech(in: empty(20, clicks: true))
        XCTAssertEqual(speech, 0)
        XCTAssertEqual(check(one, speech: speech).result, .clicks)
        XCTAssertEqual(check(one, speech: nil).result, .clicks)
        XCTAssertEqual(check(one, speech: 5).result, .quietSpeech, "the classifier gives nothing for clicks, so this is a voice with holes")
        XCTAssertEqual(check(meter(empty(20, clicks: false)), speech: 0).result, .nothing)
    }

    /// A headset can send zeros between the words. The word is there, also when it goes across a border of the seconds.
    func testOneShortWordBetweenZerosIsNoClick() {
        let word = Array(sine(1, decibels: -25).prefix(4_800))
        for lead in [0, 4_000, 8_000, 13_600, 14_400, 15_200] {
            let one = meter(Array(repeating: 0, count: 16_000 + lead), word, zeros(1))
            XCTAssertEqual(one.loudest, -25, accuracy: 1, "\(lead)")
            XCTAssertEqual(check(one, speech: 0).result, .noSpeech, "\(lead)")
        }
    }

    func testTheShareOfZerosAndTheTwoBands() {
        XCTAssertEqual(meter(empty(5, clicks: false)).zeros, 1.0 / 3, accuracy: 0.01)
        XCTAssertEqual(meter(sine(2, decibels: -20)).zeros, 0, accuracy: 0.01)
        for rate in [8_000, 16_000, 24_000, 48_000] {
            for (pitch, isLow) in [(500.0, true), (1_500, true), (3_800, false)] {
                var one = SoundMeter(rate: rate)
                one.add((0..<rate * 2).map { Float(0.1 * 2.0.squareRoot() * sin(2 * .pi * pitch * Double($0) / Double(rate))) })
                XCTAssertEqual(one.seconds, 2, accuracy: 0.001)
                XCTAssertEqual(isLow ? one.low : one.high, -20, accuracy: 1.5, "\(rate) \(pitch)")
                XCTAssertLessThan(isLow ? one.high : one.low, -26, "\(rate) \(pitch)")
            }
        }
    }

    func testTheNumbersForTheLog() {
        XCTAssertEqual(meter(sine(2, decibels: -20), zeros(2)).numbers, "seconds=4 peak-db=-17 average-db=-23 loudest-db=-20 silent-seconds=2 zero-percent=50 low-db=-23 high-db=-86")
    }

    func testItCanBeSaved() throws {
        for one in [check(meter(zeros(3)), speech: nil), check(meter(sine(3, decibels: -20)), speech: 2.5)] {
            XCTAssertEqual(try JSONDecoder().decode(SoundCheck.self, from: JSONEncoder().encode(one)), one)
        }
    }

    // MARK: Apple's classifier

    private func speech(in samples: [Float]) throws -> TimeInterval {
        let finder = try AppleSpeechFinder()
        for from in stride(from: 0, to: samples.count, by: 80_000) { try finder.add(Array(samples[from..<min(from + 80_000, samples.count)])) }
        return try finder.finish()
    }

    func testNoiseAndTonesAreNotSpeech() throws {
        var seed: UInt64 = 1, low: Float = 0
        func random() -> Float {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Float(seed >> 33) / Float(1 << 30) - 1
        }
        let white = (0..<160_000).map { _ in 0.1 * random() }
        let rumble = (0..<160_000).map { _ in low = low * 0.99 + random() * 0.02; return low }
        for (name, sound) in [("white", white), ("rumble", rumble), ("tone", sine(10, decibels: -15)), ("zeros", zeros(10))] {
            XCTAssertEqual(try speech(in: sound), 0, name)
        }
    }

    /// The Mac speaks a made-up sentence, and it goes through 8 kHz and Opus as with the glasses.
    func testSpeechIsFoundAlsoWhenQuietAndInParts() throws {
        let samples = try MadeUpSpeech.say(at: 8_000).flatMap { [$0, $0] }
        let encoder = try OpusVoiceEncoder(), size = OpusVoiceEncoder.packetSamples
        for loud in [Float(1), 0.03] {
            let packets = try stride(from: 0, to: samples.count - size, by: size).map { try encoder.encode(samples[$0..<$0 + size].map { $0 * loud }) }
            XCTAssertGreaterThan(try speech(in: LiveOpusStream().decode(packets)), 3, "\(loud)")
        }
    }

    /// Shorter than a window.
    func testAVeryShortSoundIsNoError() throws { XCTAssertEqual(try speech(in: Array(sine(1, decibels: -20).prefix(800))), 0) }
}
