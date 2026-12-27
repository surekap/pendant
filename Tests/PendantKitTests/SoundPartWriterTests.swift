import Foundation
import XCTest
@testable import PendantKit

final class SoundPartWriterTests: XCTestCase {
    private var parts: [SoundPart] = []
    private let id = UUID()

    private func writer() throws -> SoundPartWriter { try SoundPartWriter(recording: id) { self.parts.append($0) } }

    private func buffer(_ count: Int = 1_600, at seconds: TimeInterval, rate: Double = 16_000) -> SoundBuffer {
        SoundBuffer(samples: MadeUpSound.sine(count), start: MadeUpSound.time(seconds), inputRate: rate, latency: 0.1)
    }

    /// Sound without a hole, in buffers of 100 ms.
    private func add(_ seconds: Double, from start: TimeInterval = 0, to writer: SoundPartWriter) throws {
        for place in 0..<Int((seconds * 10).rounded()) { try writer.add(buffer(at: start + Double(place) / 10)) }
    }

    func testAPartHas5Seconds() throws {
        let writer = try writer()
        try add(12, to: writer)
        XCTAssertEqual(parts.map(\.header.samples), [80_000, 80_000], "a crash now loses 2 seconds")
        XCTAssertEqual(parts[0].packets.count, 250)
        try writer.end(.person, at: MadeUpSound.time(12))
        XCTAssertEqual(parts.map(\.header.samples), [80_000, 80_000, 32_000, 0])
        XCTAssertEqual(parts.map(\.header.number), [0, 1, 2, 3])
        XCTAssertEqual(parts.map(\.header.end), [nil, nil, nil, .person])
        XCTAssertTrue(parts.allSatisfy { $0.header.gapBefore == nil && $0.header.recording == id })
        XCTAssertEqual(parts[3].header.start, MadeUpSound.time(12))
    }

    func testTheStartOfEachPartFollowsTheSound() throws {
        let writer = try writer()
        // 1,700 samples do not divide 80,000, so a part begins inside a buffer.
        for place in 0..<100 { try writer.add(buffer(1_700, at: Double(place * 1_700) / 16_000)) }
        XCTAssertEqual(parts.count, 2)
        XCTAssertEqual(parts[1].header.start.seconds(since: MadeUpSound.time(0)), 5, accuracy: 0.001)
    }

    func testAPauseWritesTheRestAndMarksTheNextPart() throws {
        let writer = try writer()
        try add(1, to: writer)
        try writer.pause(.notConnected)
        try writer.pause(.interrupted) // the first reason counts
        XCTAssertEqual(parts.map(\.header.samples), [16_000])
        try add(1, from: 30, to: writer)
        try writer.end(.person, at: MadeUpSound.time(31))
        XCTAssertEqual(parts.map(\.header.gapBefore), [nil, .notConnected, nil])
        XCTAssertEqual(parts[1].header.start.seconds(since: MadeUpSound.time(0)), 30, accuracy: 0.001)
    }

    func testAPauseBeforeAnySoundIsNoGap() throws {
        let writer = try writer()
        try writer.pause(.notConnected)
        try add(5, to: writer)
        XCTAssertEqual(parts.map(\.header.gapBefore), [nil])
    }

    func testAJumpInTheTimesIsAGap() throws {
        let writer = try writer()
        try add(1, to: writer)
        try add(1, from: 1.4, to: writer) // the times of iOS are not exact
        XCTAssertEqual(parts.count, 0)
        try add(1, from: 4, to: writer)
        XCTAssertEqual(parts.map(\.header.samples), [32_000])
        try writer.end(.person, at: MadeUpSound.time(5))
        XCTAssertEqual(parts.map(\.header.gapBefore), [nil, .lost, nil])
    }

    /// The microphone runs a little slower than the clock. This is no gap, but the times of the parts follow the clock.
    func testASlowMicrophoneIsNoGap() throws {
        let writer = try writer()
        for place in 0..<1_000 { try writer.add(buffer(at: Double(place) * 0.1002)) }
        XCTAssertEqual(parts.count, 20)
        XCTAssertTrue(parts.allSatisfy { $0.header.gapBefore == nil })
        XCTAssertEqual(parts[19].header.start.seconds(since: MadeUpSound.time(0)), 95.19, accuracy: 0.02)
    }

    func testARateChangeBeginsANewPart() throws {
        let writer = try writer()
        try writer.add(buffer(at: 0))
        try writer.add(buffer(at: 0.1, rate: 8_000))
        try writer.end(.person, at: MadeUpSound.time(0.2))
        XCTAssertEqual(parts.map(\.header.inputRate), [16_000, 8_000, 8_000])
        XCTAssertEqual(parts.map(\.header.gapBefore), [nil, nil, nil])
    }

    func testAPartThatIsNotWholePacketsKeepsItsLength() throws {
        let writer = try writer()
        try writer.add(buffer(500, at: 0))
        try writer.end(.person, at: MadeUpSound.time(1))
        XCTAssertEqual(parts[0].header.samples, 500)
        XCTAssertEqual(parts[0].packets.count, 2)
    }

    func testAfterTheEndNothingIsAdded() throws {
        let writer = try writer()
        try add(1, to: writer)
        try writer.end(.person, at: MadeUpSound.time(1))
        try add(10, from: 1, to: writer)
        try writer.end(.noSpace, at: MadeUpSound.time(11))
        XCTAssertEqual(parts.count, 2)
    }

    func testNoSoundGivesNoParts() throws {
        let writer = try writer()
        try writer.end(.person, at: MadeUpSound.time(1))
        XCTAssertEqual(parts, [])
    }

    /// The disk was full for a moment. The sound stays in memory, and the end tries again.
    func testAPartThatWasNotSavedIsTriedAgainAtTheEnd() throws {
        struct Full: Error {}
        var isFull = true
        let writer = try SoundPartWriter(recording: id) { if isFull { throw Full() }; self.parts.append($0) }
        XCTAssertThrowsError(try add(5, to: writer))
        isFull = false
        try writer.end(.noSpace, at: MadeUpSound.time(5))
        XCTAssertEqual(parts.map(\.header.samples), [80_000, 0])
        XCTAssertEqual(parts.map(\.header.number), [0, 1])
    }

    func testAnEndWithAFullDiskGivesTheError() throws {
        struct Full: Error {}
        let writer = try SoundPartWriter(recording: id) { _ in throw Full() }
        try add(1, to: writer)
        XCTAssertThrowsError(try writer.end(.person, at: MadeUpSound.time(1)))
    }
}
