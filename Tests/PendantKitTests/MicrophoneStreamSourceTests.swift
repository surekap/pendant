import Domain
import Foundation
import XCTest
@testable import PendantKit

final class MicrophoneStreamSourceTests: XCTestCase {
    /// 100 ms of sound at so many seconds.
    private func buffer(_ seconds: Double, count: Int = 1_600) -> SoundBuffer {
        SoundBuffer(samples: Array(MadeUpSound.sine(1_600).prefix(count)), start: MadeUpSound.time(seconds), inputRate: 16_000, latency: 0)
    }
    private func begin(_ seconds: Double) -> Date { MadeUpSound.time(seconds).wall }

    func testHalfASecondIsOneChunk() {
        var source = MicrophoneStreamSource()
        let chunks = (0..<11).flatMap { source.take(buffer(Double($0) / 10)) }
        XCTAssertEqual(chunks.map(\.number), [0, 1])
        XCTAssertEqual(chunks.map(\.previous), [-1, 0])
        XCTAssertEqual(chunks.map(\.samples), [8_000, 8_000])
        XCTAssertEqual(chunks.map(\.packets.count), [25, 25])
        XCTAssertEqual(chunks[0].start.timeIntervalSince(begin(0)), 0, accuracy: 0.001)
        XCTAssertEqual(chunks[1].start.timeIntervalSince(begin(0.5)), 0, accuracy: 0.001)
    }

    /// The headset was away for a minute. Nothing was recorded, so nothing is missing: no gap in the text.
    func testAPauseIsNoLostSound() {
        var source = MicrophoneStreamSource(), track = LiveTrack()
        var chunks = (0..<7).flatMap { source.take(buffer(Double($0) / 10)) }
        chunks += (0..<5).flatMap { source.take(buffer(60 + Double($0) / 10)) }
        XCTAssertEqual(chunks.map(\.number), [0, 1, 2])
        XCTAssertEqual(chunks[1].samples, 3_200, "what waited before the pause is not lost")
        XCTAssertEqual(chunks[2].start.timeIntervalSince(begin(60)), 0, accuracy: 0.001)
        chunks.forEach { XCTAssertTrue(track.add($0)) }
        let events = track.play(begin(61), waits: true)
        XCTAssertFalse(events.contains { if case .gap = $0 { true } else { false } })
        XCTAssertEqual(events.compactMap { if case .audio(_, let at) = $0 { at } else { nil } }.last?.timeIntervalSince(begin(60)) ?? -1, 0, accuracy: 0.001)
    }

    func testASoundOfAnyLengthMakesWholePackets() {
        var source = MicrophoneStreamSource()
        XCTAssertEqual(source.take(buffer(0, count: 100)), [])
        let chunk = source.take(buffer(10)).first
        XCTAssertEqual(chunk?.samples, 320)
        XCTAssertEqual(chunk?.packets.count, 1)
        XCTAssertEqual(source.take(buffer(20, count: 0)), [])
        XCTAssertEqual(source.rest()?.samples, 1_600)
        XCTAssertNil(source.rest())
    }
}
