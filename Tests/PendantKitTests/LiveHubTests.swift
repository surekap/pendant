import Domain
import Foundation
import XCTest
@testable import PendantKit

final class LiveHubTests: XCTestCase {
    private let begin = Date(timeIntervalSince1970: 1_800_000_000)
    private let session = UUID()
    private var hub: LiveHub! = LiveHub()
    private let packets = try! PageFixtures.encodedPackets(frameSizes: Array(repeating: 320, count: 50)) // one second
    private func at(_ seconds: Double) -> Date { begin.addingTimeInterval(seconds) }

    /// Chunk `number` is one second of sound and starts at second `number`, if nothing else is said.
    private func chunk(_ number: Int, previous: Int? = nil, start: Double? = nil) -> LiveChunk {
        LiveChunk(number: number, previous: previous ?? number - 1, start: at(start ?? Double(number)), samples: 16_000, packets: packets)
    }

    @discardableResult
    private func send(_ chunks: [LiveChunk], state: LivePhoneState = .live, older: Int? = nil, session: UUID? = nil, at now: Double) async -> LiveAnswer {
        await hub.receive(LiveRequest(session: session ?? self.session, source: "test", state: state, olderSeconds: older, chunks: chunks), now: at(now))
    }

    /// What the hub said until now. The hub is gone after this.
    private func said() async -> [String] {
        let events = hub.events
        hub = nil
        var list: [String] = []
        for await event in events {
            switch event {
            case .began: list.append("began")
            case .audio(let samples, let time):
                let kind = samples.contains { $0 != 0 } ? "sound" : "silence"
                list.append(String(format: "%@ %.1f+%.1f", kind, time.timeIntervalSince(begin), Double(samples.count) / 16_000))
            case .gap(let from, let to): list.append(String(format: "gap %.1f-%.1f", from.timeIntervalSince(begin), to.timeIntervalSince(begin)))
            case .state(let state): list.append("\(state)")
            case .ended: list.append("ended")
            }
        }
        return list
    }

    func testWrongOrderIsPutRight() async {
        await send([chunk(1)], at: 3)
        await send([chunk(3)], at: 4)
        await send([chunk(2)], at: 5)
        let list = await said()
        XCTAssertEqual(list, ["began", "sound 1.0+1.0", "live", "sound 2.0+1.0", "sound 3.0+1.0"])
    }

    func testTheSameRequestAgainGivesNoMoreAudio() async {
        let first = await send([chunk(1), chunk(2)], at: 3), second = await send([chunk(1), chunk(2)], at: 4)
        XCTAssertEqual(first, LiveAnswer(taken: 2, stop: false))
        XCTAssertEqual(second, first)
        let list = await said()
        XCTAssertEqual(list.filter { $0.hasPrefix("sound") }.count, 2)
    }

    func testTheHighestNumberIsTheAnswer() async {
        await send([chunk(5)], at: 6)
        let answer = await send([chunk(4)], at: 7), empty = await send([], at: 8)
        XCTAssertEqual(answer.taken, 5, "a late chunk is not wanted again")
        XCTAssertEqual(empty.taken, 5)
    }

    func testAMissingChunkWaitsThreeSecondsThenIsAGap() async {
        await send([chunk(1)], at: 3)
        await send([chunk(3), chunk(4)], at: 5)
        await hub.tick(now: at(7.9))
        await send([], at: 7.9)
        await hub.tick(now: at(8))
        await send([chunk(2)], at: 9) // too late
        let list = await said()
        XCTAssertEqual(list, ["began", "sound 1.0+1.0", "live", "gap 2.0-3.0", "silence 2.0+1.0", "sound 3.0+1.0", "sound 4.0+1.0"])
    }

    func testAPauseOfThePendantIsNoLostAudio() async {
        await send([chunk(1)], at: 3)
        await send([chunk(9, previous: 1, start: 5)], at: 7)
        await send([chunk(10, start: 606)], at: 608)
        let list = await said()
        XCTAssertEqual(list.filter { $0 != "live" }, ["began", "sound 1.0+1.0", "silence 2.0+3.0", "sound 5.0+1.0", "silence 6.0+1.0", "sound 606.0+1.0"],
                       "a long pause does not become minutes of silence")
    }

    /// The times of the pages are rough. The sound goes on without a hole, and never goes back.
    func testSmallStepsAndAClockThatGoesBack() async {
        await send([chunk(1), chunk(2, start: 2.2), chunk(3, start: 1)], at: 4)
        let list = await said()
        XCTAssertEqual(list, ["began", "sound 1.0+1.0", "sound 2.0+1.0", "sound 3.0+1.0", "live"])
    }

    func testANewSessionEndsTheOldOne() async {
        await send([chunk(8)], at: 9)
        let answer = await send([chunk(2)], session: UUID(), at: 10)
        XCTAssertEqual(answer.taken, 2)
        let list = await said()
        XCTAssertEqual(list, ["began", "sound 8.0+1.0", "live", "ended", "began", "sound 2.0+1.0"])
    }

    func testStopReachesThePhone() async {
        await send([chunk(1)], at: 2)
        await hub.stop(now: at(3))
        let answer = await send([chunk(2)], at: 4), again = await send([], at: 7)
        XCTAssertTrue(answer.stop)
        XCTAssertTrue(again.stop)
        let list = await said()
        XCTAssertEqual(list, ["began", "sound 1.0+1.0", "live", "ended", "none"], "no audio comes after Stop")
    }

    func testStopOnThePhoneTakesItsLastAudio() async {
        await send([chunk(1)], at: 2)
        await send([chunk(3)], state: .ended, at: 4)
        let list = await said()
        XCTAssertEqual(list, ["began", "sound 1.0+1.0", "live", "gap 2.0-3.0", "silence 2.0+1.0", "sound 3.0+1.0", "ended", "none"])
    }

    func testAGoodbyeOfAnUnknownSessionDoesNothing() async {
        let answer = await send([], state: .ended, at: 1)
        XCTAssertFalse(answer.stop)
        let list = await said()
        XCTAssertEqual(list, [])
    }

    func testTheStates() async {
        await send([], state: .noNewAudio, at: 0)
        await send([], state: .catchingUp, older: 725, at: 1)
        await send([], state: .wrongClock, at: 2)
        await send([chunk(1)], state: .catchingUp, older: 5, at: 3)
        await hub.tick(now: at(12.9))
        await send([], state: .noNewAudio, at: 13)
        let list = await said()
        XCTAssertEqual(list, ["began", "noNewAudio", "catchingUp(minutes: 12)", "wrongClock", "sound 1.0+1.0", "live", "noNewAudio"])
    }

    func testNoContactAfterFifteenSeconds() async {
        await send([chunk(1)], at: 2)
        await hub.tick(now: at(16.9))
        await hub.tick(now: at(17))
        await send([], state: .noNewAudio, at: 18)
        let list = await said()
        XCTAssertEqual(list, ["began", "sound 1.0+1.0", "live", "noNewAudio", "noContact", "noNewAudio"])
    }

    func testAfterSleepTheSessionGoesOnWithAGap() async {
        await send([chunk(1)], at: 2)
        await hub.tick(now: at(400))
        await send([chunk(300)], at: 401)
        await hub.tick(now: at(404))
        let list = await said()
        XCTAssertEqual(list, ["began", "sound 1.0+1.0", "live", "noContact", "live", "gap 2.0-300.0", "silence 2.0+1.0", "sound 300.0+1.0"])
    }

    func testItEndsAfterFifteenMinutesWithoutAPage() async {
        await send([], state: .catchingUp, older: 60, at: 100)
        await send([], state: .noNewAudio, at: 999)
        await hub.tick(now: at(999))
        await hub.tick(now: at(1_000))
        let list = await said()
        XCTAssertEqual(list, ["began", "catchingUp(minutes: 1)", "noNewAudio", "ended", "none"])
    }

    /// The Mac slept for an hour, and the iPhone still sends.
    func testTheSameSessionBeginsAgainAfterItEndedByTime() async {
        await send([chunk(1)], at: 2)
        await hub.tick(now: at(3_600))
        let answer = await send([chunk(3_000)], at: 3_601)
        XCTAssertFalse(answer.stop)
        await hub.tick(now: at(3_604))
        let list = await said()
        XCTAssertEqual(list, ["began", "sound 1.0+1.0", "live", "ended", "none", "began", "live", "gap 2.0-3000.0", "silence 2.0+1.0", "sound 3000.0+1.0"],
                       "the Mac slept, and the reader must see that audio is missing")
    }

    func testItSaysIfASessionGoesOn() async {
        let hub = LiveHub(), before = await hub.hasSession
        XCTAssertFalse(before)
        _ = await hub.receive(LiveRequest(session: UUID(), source: "test", state: .noNewAudio, chunks: []), now: begin)
        let during = await hub.hasSession
        XCTAssertTrue(during)
        await hub.stop(now: begin)
        let after = await hub.hasSession
        XCTAssertFalse(after)
    }
}
