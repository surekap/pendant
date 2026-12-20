import Domain
import PendantKit
import XCTest
@testable import Pendant

/// A Mac that answers as the test says. Nothing leaves the app.
final class FakeMac: URLProtocol {
    nonisolated(unsafe) static var answer: @Sendable (URLRequest, Data) -> (Int, Data) = { _, _ in (500, Data()) }
    nonisolated(unsafe) static var headers: [String: String] = [:]
    static var settings: URLSessionConfiguration {
        let settings = URLSessionConfiguration.ephemeral
        settings.protocolClasses = [FakeMac.self]
        return settings
    }
    static let link = PhoneLinkCode(host: "100.64.0.1", port: 8765, key: String(repeating: "0f", count: 32))

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { body.append(contentsOf: buffer[..<count]) }
            stream.close()
        }
        let (status, data) = Self.answer(request, body)
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: Self.headers)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    /// Takes all pages of a bundle, as the Mac does.
    static func store(_ body: Data, problem: @Sendable (String) -> String? = { _ in nil }) -> (Int, Data) {
        guard let pages = try? PageBundle.decode(body) else { return (422, Data()) }
        let answer = PagesAnswer(pages: pages.map { page in
            if let problem = problem(page.name) { return PageAnswer(name: page.name, problem: problem) }
            return PageAnswer(name: page.name, sha256: PendantPageLedger.sha256Hex(page.data))
        })
        return (200, try! PhoneLink.encoder.encode(answer))
    }
}

final class BundleTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testABundleWaitsForEnoughPagesOrAMinute() {
        func may(_ pages: Int, age: TimeInterval, open: Int = 0, leaving: Bool = false) -> Bool {
            BundlePlan.mayMake(pages: pages, oldest: now.addingTimeInterval(-age), open: open, isLeaving: leaving, at: now)
        }
        XCTAssertFalse(may(0, age: 0))
        XCTAssertFalse(may(19, age: 59))
        XCTAssertTrue(may(20, age: 0))
        XCTAssertTrue(may(1, age: 60))
        XCTAssertTrue(may(400, age: 0, open: 3))
        XCTAssertFalse(may(400, age: 9_999, open: 4))
        XCTAssertTrue(may(1, age: 0, leaving: true), "the last pages must not wait for the next wake")
        XCTAssertFalse(may(1, age: 0, open: 1, leaving: true))
        XCTAssertTrue(may(1, age: -10), "the clock was set back")
    }

    func testOnlyAHashConfirmsAPage() throws {
        let body = try PhoneLink.encoder.encode(PagesAnswer(pages: [
            PageAnswer(name: "a", sha256: "1"), PageAnswer(name: "b", problem: "conflict"), PageAnswer(name: "c", problem: "notStored"), PageAnswer(name: "d"),
            PageAnswer(name: "e", sha256: "2", problem: "badHash")]))
        let answer = BundleAnswer(status: 200, body: body)
        XCTAssertEqual(answer.confirmed, ["a": "1"])
        XCTAssertEqual(answer.refused, ["b": "conflict", "e": "badHash"])
        XCTAssertEqual(answer.notStored, ["c", "d"])
        XCTAssertEqual(answer.whole, .answered)
        // The receiver of the test app answered like this.
        XCTAssertEqual(BundleAnswer(status: 200, body: Data(#"{"sha256":"1"}"#.utf8)).whole, .tryAgain)
        for (status, whole) in [(401, BundleAnswer.Whole.wrongKey), (404, .tryAgain), (422, .refused), (413, .refused), (500, .tryAgain), (503, .tryAgain)] {
            let answer = BundleAnswer(status: status, body: body)
            XCTAssertEqual(answer.whole, whole)
            XCTAssertEqual(answer.confirmed, [:], "\(status)")
        }
    }

    func testTheFilesOfABundleSurviveANewStart() throws {
        let made = try MadeUpPages()
        let files = BundleFiles(folder: made.file("bundles")), record = try made.page(1)
        let bundle = try files.write([BundledPage(name: record.key, sha256: record.rawPageHash, data: Data("page 1".utf8))])
        let other = try files.write([])
        XCTAssertEqual(BundleFiles(folder: made.file("bundles")).names(bundle.id), [record.key])
        XCTAssertEqual(PendantPageLedger.sha256Hex(try Data(contentsOf: files.body(bundle.id))), bundle.sha256)
        files.keepOnly([bundle.id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.body(other.id).path))
        files.remove(bundle.id)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: made.file("bundles").path), [])
    }
}

@MainActor
final class UploaderTests: XCTestCase {
    private var made: MadeUpPages!
    override func setUp() async throws { made = try MadeUpPages() }

    private func until(_ what: () -> Bool) async { for _ in 0..<250 where !what() { try? await Task.sleep(for: .milliseconds(20)) } }

    private func uploader(_ pages: [PendantPageRecord]) throws -> Uploader {
        let uploader = Uploader(journal: Journal(), bundles: made.file("bundles"), makeSession: { URLSession(configuration: FakeMac.settings, delegate: $0, delegateQueue: .main) })
        (uploader.isAllowed, uploader.macIsReady, uploader.link) = (true, true, FakeMac.link)
        var queue = try UploadQueue(file: made.file("confirmed"))
        queue.add(pages)
        uploader.start(ledger: made.ledger, queue: queue, newestPage: nil)
        return uploader
    }

    func testAllPagesAreConfirmedInFewUploads() async throws {
        let pages = try made.pages(0..<900)
        nonisolated(unsafe) var uploads = 0
        FakeMac.answer = { request, body in
            uploads += 1
            XCTAssertEqual(request.url?.path, "/v1/pages")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-SHA256"), PendantPageLedger.sha256Hex(body))
            return FakeMac.store(body)
        }
        let uploader = try uploader(pages)
        await until { uploader.waiting == 0 && uploader.bundlesWithIOS == 0 }
        XCTAssertEqual(uploader.waiting, 0)
        XCTAssertEqual(uploads, 3)
        XCTAssertEqual(uploader.confirmedHash(pages[899].identity), pages[899].rawPageHash)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: made.file("bundles").path), [])
    }

    func testAPageThatTheMacRefusesDoesNotStopTheOthers() async throws {
        let pages = try made.pages(0..<30), bad = pages[3].key
        FakeMac.answer = { _, body in FakeMac.store(body) { $0 == bad ? "conflict" : nil } }
        let uploader = try uploader(pages)
        await until { uploader.waiting == 1 }
        XCTAssertEqual(uploader.waiting, 1)
        XCTAssertEqual(uploader.refused, 1)
        XCTAssertNil(uploader.confirmedHash(pages[3].identity))
    }

    func testAWholeBundleThatIsRefusedIsCutUntilTheBadPageIsAlone() async throws {
        let pages = try made.pages(0..<50), bad = pages[7].key
        FakeMac.answer = { _, body in (try? PageBundle.decode(body))?.contains { $0.name == bad } == true ? (422, Data()) : FakeMac.store(body) }
        let uploader = try uploader(pages)
        await until { uploader.waiting == 1 && uploader.refused == 1 }
        XCTAssertEqual(uploader.waiting, 1)
        XCTAssertEqual(uploader.refused, 1)
    }

    func testAnotherReceiverConfirmsNothing() async throws {
        let pages = try made.pages(0..<30)
        nonisolated(unsafe) var status = 404
        let before = UserDefaults.standard.object(forKey: "Phone.lastConfirmed") as? Date
        FakeMac.answer = { _, _ in (status, Data(#"{"sha256":"0"}"#.utf8)) }
        for next in [404, 200, 503] {
            status = next
            let uploader = try uploader(pages)
            await until { uploader.isPausing }
            XCTAssertTrue(uploader.isPausing, "\(next)")
            XCTAssertEqual(uploader.waiting, 30, "\(next)")
            XCTAssertEqual(uploader.lastConfirmed, before)
        }
    }

    func testBeforeTheMacIsReadyNothingIsSent() async throws {
        nonisolated(unsafe) var uploads = 0
        FakeMac.answer = { _, body in uploads += 1; return FakeMac.store(body) }
        let uploader = Uploader(journal: Journal(), bundles: made.file("bundles"), makeSession: { URLSession(configuration: FakeMac.settings, delegate: $0, delegateQueue: .main) })
        (uploader.isAllowed, uploader.macIsReady, uploader.link) = (true, false, FakeMac.link)
        var queue = try UploadQueue(file: made.file("confirmed"))
        queue.add(try made.pages(0..<30))
        uploader.start(ledger: made.ledger, queue: queue, newestPage: nil)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(uploads, 0)
        uploader.macAnswered()
        uploader.hurry()
        await until { uploader.waiting == 0 }
        XCTAssertEqual(uploader.waiting, 0)
    }

    func testDuringAPauseTheSystemGetsOneUploadForLater() async throws {
        FakeMac.answer = { _, _ in (503, Data()) }
        let uploader = try uploader(try made.pages(0..<900))
        await until { uploader.isPausing && uploader.bundlesWithIOS == 0 }
        uploader.send()
        XCTAssertEqual(uploader.bundlesWithIOS, 0)
        uploader.send(isLeaving: true)
        XCTAssertEqual(uploader.bundlesWithIOS, 1)
        uploader.send(isLeaving: true)
        XCTAssertEqual(uploader.bundlesWithIOS, 1)
        uploader.cancelAll()
    }

    func testAMacThatRefusesEverythingIsNotAskedAllTheTime() async throws {
        nonisolated(unsafe) var uploads = 0
        FakeMac.answer = { _, _ in uploads += 1; return (422, Data()) }
        let uploader = try uploader(try made.pages(0..<50))
        await until { uploader.isPausing }
        XCTAssertTrue(uploader.isPausing)
        XCTAssertEqual(uploader.waiting, 50)
        XCTAssertLessThan(uploads, 30, "four at a time, until single pages are refused")
    }
}
