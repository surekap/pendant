import Domain
import Foundation
import XCTest
@testable import Pendant
@testable import PendantKit

@MainActor
final class LiveTests: XCTestCase {
    private let mac = PhoneLinkCode(host: "100.64.0.1", port: 8765, key: String(repeating: "a", count: 64))

    func testGoLiveNeedsTheCollectorAndTheLink() {
        XCTAssertTrue(Live.mayStart(step: .collect, link: mac, pendant: .ready))
        XCTAssertFalse(Live.mayStart(step: .addPendant, link: mac, pendant: .ready), "the iPhone does not collect")
        XCTAssertFalse(Live.mayStart(step: .collect, link: nil, pendant: .ready))
        XCTAssertFalse(Live.mayStart(step: .collect, link: mac, pendant: .connecting))
        XCTAssertFalse(Live.mayStart(step: .collect, link: mac, pendant: nil))
    }

    func testTheTextOfEachState() {
        XCTAssertEqual(Live.text(.live), "Live")
        XCTAssertEqual(Live.text(.catchingUp(minutes: 12)), "Catching up: about 12 min of older audio")
        XCTAssertEqual(Live.text(.noNewAudio), "No new audio")
        XCTAssertEqual(Live.text(.macDoesNotAnswer), "The Mac does not answer")
        XCTAssertEqual(Live.text(.macTooOld), "Update Chinwaggle on your Mac")
        XCTAssertEqual(Live.text(.wrongClock), "The clock of the Pendant is wrong")
    }

    @MainActor private final class Count {
        private(set) var value = 0
        func add(_ more: Int) { value += more }
    }

    /// The same pages, with live on and off, give the same stored files and the same list for the Mac.
    func testLivePagesNeverReachTheUploadQueue() async throws {
        let begin = Date.now.addingTimeInterval(-6)
        func run(live isOn: Bool) async throws -> (files: [String: String], next: [String], waiting: Int, sent: Int) {
            let made = try MadeUpPages()
            var queue = try UploadQueue(file: made.file("confirmed"))
            let sent = Count()
            let live = Live { request in
                await sent.add(request.chunks.count)
                return .taken(LiveAnswer(taken: request.chunks.map(\.number).max(), stop: false))
            }
            if isOn { live.start() }
            for index in 0..<4 {
                let data = MadeUpPage.data(at: Date(timeIntervalSince1970: (begin.timeIntervalSince1970 + Double(index) * 1.5).rounded()))
                let record = try made.page(index, data: data, at: 0)
                live.take(PendantPageIngestion(result: .stored(record), storageBuffer: PendantStorageBuffer(ingestType: nil, session: 1, run: 2, sequence: UInt64(index), pageIndex: UInt64(index), flashPage: data, pageError: nil), summary: try FlashPageParser().decode(data), arrivedHash: record.rawPageHash))
                queue.add([record])
            }
            for _ in 0..<100 where isOn && sent.value < 4 { try await Task.sleep(for: .milliseconds(20)) }
            await live.stop()
            let files = Dictionary(uniqueKeysWithValues: made.ledger.records.map { ($0.key, $0.rawPageHash) })
            return (files, queue.next(limit: 10, inFlight: []).map(\.key), queue.waiting, sent.value)
        }
        let with = try await run(live: true), without = try await run(live: false)
        XCTAssertEqual(with.sent, 4)
        XCTAssertEqual(without.sent, 0)
        XCTAssertEqual(with.files, without.files)
        XCTAssertEqual(with.next, without.next)
        XCTAssertEqual(with.waiting, 4, "a live answer confirms nothing")
        XCTAssertEqual(without.waiting, 4)
    }

    func testTheAnswersOfTheMac() async {
        func reply(_ status: Int, _ body: String = "{}") async -> String {
            FakeLiveMac.answer = (status, Data(body.utf8))
            let settings = URLSessionConfiguration.ephemeral
            settings.protocolClasses = [FakeLiveMac.self]
            let request = LiveRequest(session: UUID(), source: "test", state: .noNewAudio, chunks: [])
            return switch await MacClient(mac, session: URLSession(configuration: settings)).live(request) {
            case .taken(let answer): "taken \(answer.taken.map(String.init) ?? "nil") \(answer.stop)"
            case .notFound: "not found"
            case .wrongKey: "wrong key"
            case .failed: "failed"
            }
        }
        var got = await reply(200, #"{"taken":7,"stop":true}"#)
        XCTAssertEqual(got, "taken 7 true")
        XCTAssertEqual(FakeLiveMac.asked?.url?.path(), "/v1/live")
        XCTAssertEqual(FakeLiveMac.asked?.httpMethod, "POST")
        XCTAssertEqual(FakeLiveMac.asked?.timeoutInterval, 5)
        got = await reply(404)
        XCTAssertEqual(got, "not found")
        got = await reply(401)
        XCTAssertEqual(got, "wrong key")
        got = await reply(503)
        XCTAssertEqual(got, "failed")
        got = await reply(200, "nonsense")
        XCTAssertEqual(got, "failed")
    }
}

private final class FakeLiveMac: URLProtocol {
    nonisolated(unsafe) static var answer = (status: 200, body: Data())
    nonisolated(unsafe) static var asked: URLRequest?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.asked = request
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: Self.answer.status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.answer.body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
