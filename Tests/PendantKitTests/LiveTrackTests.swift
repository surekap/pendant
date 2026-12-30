import Domain
import Foundation
import XCTest
@testable import PendantKit

/// The order, the missing chunks and the pauses are tested through the hub, in `LiveHubTests`.
final class LiveTrackTests: XCTestCase {
    private let begin = Date(timeIntervalSince1970: 1_800_000_000)
    private let packets = try! PageFixtures.encodedPackets(frameSizes: Array(repeating: 320, count: 50)) // one second
    private func chunk(_ number: Int, previous: Int? = nil) -> LiveChunk {
        LiveChunk(number: number, previous: previous ?? number - 1, start: begin.addingTimeInterval(Double(number)), samples: 16_000, packets: packets)
    }

    /// The iPhone was away for longer than it keeps sound: the lost part is one gap, without a wait.
    func testMuchSoundAtOnceAfterAHole() {
        var track = LiveTrack()
        XCTAssertTrue(track.add(chunk(1)))
        _ = track.play(begin, waits: true)
        for number in 100..<110 { XCTAssertTrue(track.add(chunk(number))) }
        XCTAssertFalse(track.add(chunk(105)))
        let events = track.play(begin, waits: false)
        let gaps = events.compactMap { event -> ClosedRange<Double>? in
            if case .gap(let from, let to) = event { from.timeIntervalSince(begin)...to.timeIntervalSince(begin) } else { nil }
        }
        XCTAssertEqual(gaps, [2...100])
        let seconds = events.compactMap { event -> Int? in if case .audio(let samples, _) = event { samples.count } else { nil } }.reduce(0, +) / 16_000
        XCTAssertEqual(seconds, 11, "ten seconds of sound, and one of silence instead of the hole")
        XCTAssertFalse(track.add(chunk(109)), "it was played")
    }
}
