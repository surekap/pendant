import Foundation
import XCTest
@testable import PendantKit

/// Made-up sound: no real recording.
enum MadeUpSound {
    static func sine(_ count: Int, hertz: Float = 440, from first: Int = 0) -> [Float] {
        (first..<first + count).map { 0.4 * sin(2 * .pi * hertz * Float($0) / 16_000) }
    }

    static let clockID = UUID()
    static func time(_ seconds: TimeInterval, wall shift: TimeInterval = 0, clockID: UUID = clockID) -> SoundTime {
        SoundTime(wall: Date(timeIntervalSince1970: 1_800_000_000 + seconds + shift), uptime: 5_000 + seconds, clockID: clockID)
    }

    static func part(_ number: Int = 0, of recording: UUID, at seconds: TimeInterval = 0, samples: Int = 1_600, gap: SoundPart.Gap? = nil, end: SoundPart.End? = nil) throws -> SoundPart {
        let encoder = try OpusVoiceEncoder()
        let sound = sine(end == nil ? samples : 0)
        let packets = try stride(from: 0, to: sound.count, by: 320).map { try encoder.encode(Array(sound[$0..<$0 + 320])) }
        return SoundPart(header: .init(recording: recording, number: number, start: time(seconds), samples: sound.count, inputRate: 16_000, latency: 0.1, gapBefore: gap, end: end), packets: packets)
    }
}

final class SoundPartTests: XCTestCase {
    func testAPartComesBackFromItsBytes() throws {
        let part = try MadeUpSound.part(3, of: UUID(), gap: .interrupted)
        XCTAssertEqual(try SoundPart(decoding: part.encoded()), part)
        let end = try MadeUpSound.part(4, of: UUID(), end: .person)
        XCTAssertEqual(try SoundPart(decoding: end.encoded()), end)
    }

    func testEachDamagedByteIsFound() throws {
        let good = try MadeUpSound.part(of: UUID()).encoded()
        for place in [0, 9, good.count / 2, good.count - 1] {
            var bad = good
            bad[place] ^= 0x10
            XCTAssertThrowsError(try SoundPart(decoding: bad), "byte \(place)")
        }
        XCTAssertThrowsError(try SoundPart(decoding: good.dropLast()))
        XCTAssertThrowsError(try SoundPart(decoding: Data()))
        XCTAssertThrowsError(try SoundPart(decoding: Data(count: 40)))
    }

    func testPacketsKeepTheSound() throws {
        // A sound that is never the same, so that the search finds one delay only.
        let sound = (0..<16_000).map { 0.4 * sin(2 * Float.pi * (300 + Float($0) / 40) * Float($0) / 16_000) }
        let encoder = try OpusVoiceEncoder()
        let packets = try stride(from: 0, to: sound.count, by: 320).map { try encoder.encode(Array(sound[$0..<$0 + 320])) }
        let heard = try LiveOpusStream().decode(packets)
        XCTAssertEqual(heard.count, sound.count)
        let best = (0..<400).map { delay -> Float in
            var both: Float = 0, one: Float = 0, two: Float = 0
            for place in 2_000..<12_000 {
                let (a, b) = (sound[place], heard[place + delay])
                both += a * b; one += a * a; two += b * b
            }
            return both / (one * two).squareRoot()
        }.max() ?? 0
        XCTAssertGreaterThan(best, 0.9)
    }

    func testTheRateIsAbout32Kilobits() throws {
        var numbers = SystemRandomNumberGenerator(), last: Float = 0
        let encoder = try OpusVoiceEncoder()
        var bytes = 0
        for _ in 0..<500 {
            let sound = (0..<320).map { _ -> Float in last = 0.9 * last + Float.random(in: -0.1...0.1, using: &numbers); return last }
            bytes += try encoder.encode(sound).count
        }
        XCTAssertGreaterThan(bytes * 8 / 10, 25_000)
        XCTAssertLessThan(bytes * 8 / 10, 40_000)
    }

    func testTheEncoderTakesOnlyWholePackets() throws {
        XCTAssertThrowsError(try OpusVoiceEncoder().encode([0, 0]))
    }

    func testAClockChangeDoesNotChangeTheDistance() {
        let first = MadeUpSound.time(0), second = MadeUpSound.time(7, wall: -3_600)
        XCTAssertEqual(second.seconds(since: first), 7, accuracy: 0.001)
        let other = MadeUpSound.time(7, clockID: UUID())
        XCTAssertEqual(other.seconds(since: first), 7, accuracy: 0.001)
        XCTAssertEqual(first.adding(2).seconds(since: first), 2, accuracy: 0.001)
        XCTAssertEqual(first.adding(2).wall.timeIntervalSince(first.wall), 2, accuracy: 0.001)
    }
}
