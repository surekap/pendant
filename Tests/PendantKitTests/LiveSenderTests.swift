import Domain
import Foundation
import XCTest
@testable import PendantKit

@MainActor
final class LiveSenderTests: XCTestCase {
    /// The Mac of a test: it notes the requests, and can keep an answer back.
    @MainActor private final class Mac {
        var requests: [LiveRequest] = []
        var reply: (LiveRequest) -> LiveSender.Reply = { .taken(LiveAnswer(taken: $0.chunks.map(\.number).max(), stop: false)) }
        var holds = false
        private var waiting: [CheckedContinuation<Void, Never>] = []
        func answer(_ request: LiveRequest) async -> LiveSender.Reply {
            requests.append(request)
            if holds { await withCheckedContinuation { waiting.append($0) } }
            return reply(request)
        }
        func letGo() { holds = false; waiting.forEach { $0.resume() }; waiting = [] }
        var numbers: [[Int]] { requests.map { $0.chunks.map(\.number) } }
    }

    private let mac = Mac()
    private let begin = Date(timeIntervalSince1970: 1_800_000_000)
    private lazy var sender = LiveSender { [mac] in await mac.answer($0) }
    private func at(_ seconds: Double) -> Date { begin.addingTimeInterval(seconds) }
    private func chunk(_ number: Int, seconds: Double = 1.5) -> PendantStreamSource.Result {
        .chunk(LiveChunk(number: number, previous: number - 1, start: at(Double(number)), samples: Int(seconds * 16_000), packets: [Data([0xF8])]))
    }
    private func wait(_ check: () -> Bool) async { for _ in 0..<1_000 where !check() { await Task.yield() } }

    func testNothingGoesWithoutASession() async {
        sender.take(chunk(1), now: at(0))
        await sender.tick(now: at(10))
        XCTAssertTrue(mac.requests.isEmpty)
    }

    func testChunksWaitAndGoTogether() async {
        sender.start(now: at(0))
        mac.holds = true
        sender.take(chunk(1), now: at(1))
        let first = Task { await sender.tick(now: at(1)) }
        await wait { mac.requests.count == 1 }
        for number in 2...4 { sender.take(chunk(number), now: at(2)) }
        await sender.tick(now: at(2)) // one request at a time
        XCTAssertEqual(mac.numbers, [[1]])
        mac.letGo()
        await first.value
        XCTAssertEqual(mac.numbers, [[1], [2, 3, 4]])
        XCTAssertEqual(Set(mac.requests.map(\.session)).count, 1)
        XCTAssertEqual(mac.requests[0].source, "limitless-pendant")
    }

    func testAtMostTwentyChunksInARequest() async {
        sender.start(now: at(0))
        for number in 1...25 { sender.take(chunk(number), now: at(1)) }
        await sender.tick(now: at(1))
        XCTAssertEqual(mac.numbers, [Array(1...20), Array(21...25)])
    }

    func testOnlyWhatTheMacTookIsForgotten() async {
        sender.start(now: at(0))
        mac.reply = { _ in .taken(LiveAnswer(taken: 2, stop: false)) }
        for number in 1...3 { sender.take(chunk(number), now: at(1)) }
        await sender.tick(now: at(1))
        await sender.tick(now: at(5))
        XCTAssertEqual(mac.numbers.first, [1, 2, 3])
        XCTAssertEqual(mac.numbers.last, [3])
    }

    func testSixtySecondsWaitAtMost() async {
        sender.start(now: at(0))
        mac.reply = { _ in .failed }
        for number in 1...70 { sender.take(chunk(number, seconds: 1), now: at(1)) }
        mac.reply = { .taken(LiveAnswer(taken: $0.chunks.map(\.number).max(), stop: false)) }
        await sender.tick(now: at(1))
        XCTAssertEqual(mac.numbers.flatMap { $0 }, Array(11...70), "the oldest go")
    }

    func testAnEmptyRequestAfterThreeSeconds() async {
        sender.start(now: at(0))
        await sender.tick(now: at(0))
        XCTAssertEqual(mac.numbers, [[]], "the Mac shows the session at once")
        await sender.tick(now: at(2.9))
        XCTAssertEqual(mac.requests.count, 1)
        await sender.tick(now: at(3))
        XCTAssertEqual(mac.numbers, [[], []])
        XCTAssertEqual(mac.requests.last?.state, .noNewAudio)
    }

    func testStopFromTheMacEnds() async {
        sender.start(now: at(0))
        mac.reply = { _ in .taken(LiveAnswer(taken: nil, stop: true)) }
        await sender.tick(now: at(0))
        XCTAssertEqual(sender.state, .ended)
        await sender.tick(now: at(10))
        XCTAssertEqual(mac.requests.count, 1)
    }

    func testStopSendsEndedOnce() async {
        sender.start(now: at(0))
        sender.take(chunk(1), now: at(1))
        await sender.stop(now: at(1))
        await sender.stop(now: at(1))
        await sender.tick(now: at(9))
        XCTAssertEqual(mac.requests.map(\.state), [.ended])
        XCTAssertEqual(mac.numbers, [[1]], "the last audio goes too")
        XCTAssertEqual(sender.state, .ended)
    }

    func testStopDuringARequestEndsAfterIt() async {
        sender.start(now: at(0))
        mac.holds = true
        let first = Task { await sender.tick(now: at(0)) }
        await wait { mac.requests.count == 1 }
        await sender.stop(now: at(1))
        XCTAssertEqual(sender.state, .ended)
        mac.letGo()
        await first.value
        XCTAssertEqual(mac.requests.map(\.state), [.noNewAudio, .ended])
        XCTAssertEqual(sender.state, .ended)
    }

    func testANewSessionHasANewNameAndNoOldAudio() async {
        sender.start(now: at(0))
        sender.take(chunk(1), now: at(1))
        mac.reply = { _ in .failed }
        await sender.stop(now: at(1))
        sender.start(now: at(2))
        await sender.tick(now: at(2))
        XCTAssertEqual(mac.numbers.last, [])
        XCTAssertNotEqual(mac.requests.first?.session, mac.requests.last?.session)
    }

    func testNotFoundIsAnOldMac() async {
        sender.start(now: at(0))
        mac.reply = { _ in .notFound }
        await sender.tick(now: at(0))
        XCTAssertEqual(sender.state, .macTooOld)
    }

    func testAWrongKeyAndNoNetworkTryAgain() async {
        for problem in [LiveSender.Reply.wrongKey, .failed] {
            mac.requests = []
            sender.start(now: at(0))
            mac.reply = { _ in problem }
            sender.take(chunk(1), now: at(1))
            await sender.tick(now: at(1))
            XCTAssertEqual(sender.state, .macDoesNotAnswer)
            await sender.tick(now: at(2))
            XCTAssertEqual(mac.requests.count, 1, "not at once")
            mac.reply = { .taken(LiveAnswer(taken: $0.chunks.map(\.number).max(), stop: false)) }
            await sender.tick(now: at(4))
            XCTAssertEqual(mac.numbers, [[1], [1]])
            XCTAssertEqual(sender.state, .live)
        }
    }

    func testLiveWinsOverCatchingUpForTenSeconds() async {
        sender.start(now: at(0))
        sender.take(chunk(1), now: at(1))
        await sender.tick(now: at(1))
        sender.take(.older(seconds: 725), now: at(9))
        await sender.tick(now: at(10.9))
        XCTAssertEqual(sender.state, .live)
        sender.take(.older(seconds: 725), now: at(11))
        await sender.tick(now: at(11))
        XCTAssertEqual(sender.state, .catchingUp(minutes: 12))
        await sender.tick(now: at(14)) // three seconds after the last request
        XCTAssertEqual(mac.requests.last?.state, .catchingUp)
        XCTAssertEqual(mac.requests.last?.olderSeconds, 725)
        await sender.tick(now: at(21.1))
        XCTAssertEqual(sender.state, .noNewAudio)
    }

    func testTheWrongClockShows() async {
        sender.start(now: at(0))
        sender.take(.wrongClock, now: at(1))
        await sender.tick(now: at(1))
        XCTAssertEqual(sender.state, .wrongClock)
        XCTAssertEqual(mac.requests.last?.state, .wrongClock)
    }

    func testItEndsAfterFifteenMinutesWithoutAPage() async {
        sender.start(now: at(0))
        await sender.tick(now: at(899))
        XCTAssertNotEqual(sender.state, .ended)
        await sender.tick(now: at(900))
        XCTAssertEqual(sender.state, .ended)
        XCTAssertEqual(mac.requests.last?.state, .ended)
    }

    func testOldPagesKeepTheSessionOpen() async {
        sender.start(now: at(0))
        sender.take(.older(seconds: 5_000), now: at(600))
        sender.take(.nothing, now: at(800))
        await sender.tick(now: at(1_699))
        XCTAssertNotEqual(sender.state, .ended)
        await sender.tick(now: at(1_700))
        XCTAssertEqual(sender.state, .ended)
    }
}
