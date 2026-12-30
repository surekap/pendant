import Domain
import Foundation
import XCTest
@testable import PendantKit

final class LiveWatchTests: XCTestCase {
    private let begin = Date(timeIntervalSince1970: 1_800_000_000)
    private func at(_ seconds: Double) -> Date { begin.addingTimeInterval(seconds) }
    private func chunk(_ number: Int = 1) -> PendantStreamSource.Result { .chunk(LiveChunk(number: number, previous: number - 1, start: begin, samples: 320, packets: [])) }

    func testBeforeTheFirstSound() {
        let watch = LiveWatch(start: begin)
        XCTAssertEqual(watch.state(now: at(1), isConnected: true), .waiting)
        XCTAssertEqual(watch.state(now: at(1), isConnected: false), .noPendant)
    }

    func testLiveStaysTenSecondsAfterTheLastSound() {
        var watch = LiveWatch(start: begin)
        watch.take(chunk(), now: at(5))
        XCTAssertEqual(watch.state(now: at(14.9), isConnected: false), .live)
        XCTAssertEqual(watch.state(now: at(15), isConnected: true), .noNewAudio)
        XCTAssertEqual(watch.state(now: at(15), isConnected: false), .noPendant)
    }

    func testOldSoundFirst() {
        var watch = LiveWatch(start: begin)
        watch.take(.older(seconds: 720), now: at(1))
        XCTAssertEqual(watch.state(now: at(2), isConnected: true), .olderFirst(minutes: 12))
        watch.take(.older(seconds: 40), now: at(3))
        XCTAssertEqual(watch.state(now: at(4), isConnected: true), .olderFirst(minutes: 1))
        watch.take(chunk(), now: at(5))
        XCTAssertEqual(watch.state(now: at(5), isConnected: true), .live)
    }

    func testAWrongClock() {
        var watch = LiveWatch(start: begin)
        watch.take(.older(seconds: 720), now: at(1))
        watch.take(.wrongClock, now: at(2))
        XCTAssertEqual(watch.state(now: at(3), isConnected: true), .wrongClock)
        XCTAssertEqual(watch.state(now: at(12), isConnected: true), .waiting)
    }

    func testItIsOverAfterFifteenMinutesWithoutAPage() {
        var watch = LiveWatch(start: begin)
        XCTAssertFalse(watch.isOver(now: at(899)))
        XCTAssertTrue(watch.isOver(now: at(900)))
        watch.take(.nothing, now: at(600))
        XCTAssertFalse(watch.isOver(now: at(1_499)), "also a page without sound shows that the Pendant is there")
        XCTAssertTrue(watch.isOver(now: at(1_500)))
    }
}
