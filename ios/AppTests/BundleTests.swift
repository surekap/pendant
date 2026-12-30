import Domain
@testable import PendantKit
import XCTest
@testable import Pendant

/// A Mac that answers as the test says. Nothing leaves the app.
final class FakeMac: URLProtocol {
    typealias Answer = @Sendable (URLRequest, Data) -> (Int, Data)
    private static let state = Locked<(answer: Answer, headers: [String: String])>(({ _, _ in (500, Data()) }, [:]))
    static var answer: Answer { get { state.value.answer } set { state.value.answer = newValue } }
    static var headers: [String: String] { get { state.value.headers } set { state.value.headers = newValue } }
    static var settings: URLSessionConfiguration {
        let settings = URLSessionConfiguration.ephemeral
        settings.protocolClasses = [FakeMac.self]
        return settings
    }
    /// The sessions of one test. After its end, they reach nobody: an app that started goes on, and would talk to the
    /// false Mac of a later test.
    static func settings(of test: String) -> URLSessionConfiguration {
        let settings = settings
        settings.httpAdditionalHeaders = [testHeader: test]
        return settings
    }
    static func ended(_ test: String) { endedTests.value.insert(test) }
    private static let testHeader = "X-Test", endedTests = Locked<Set<String>>([])
    static let invalidProof = Locked(false)
    static let link = PhoneLinkCode(host: "100.64.0.1", port: 8765, key: String(repeating: "0f", count: 32))

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        if let test = request.value(forHTTPHeaderField: Self.testHeader), Self.endedTests.value.contains(test) {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { body.append(contentsOf: buffer[..<count]) }
            stream.close()
        }
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        let data: Data
        do {
            let direct = try DirectLink(Self.link)
            let id = try XCTUnwrap(request.url.flatMap { UUID(uuidString: $0.lastPathComponent) })
            if request.url?.path.hasPrefix("/v2/proof/") == true {
                XCTAssertTrue(body.isEmpty)
                data = try direct.proof(challenge: Self.invalidProof.value ? UUID() : id, ticket: UUID())
            } else {
                let (call, content) = try direct.decodeRequest(ticket: id, data: body)
                var inner = URLRequest(url: URL(string: call.target, relativeTo: Self.link.hello)!.absoluteURL)
                inner.httpMethod = call.method
                inner.allHTTPHeaderFields = call.headers
                inner.timeoutInterval = request.timeoutInterval
                let (status, reply) = Self.answer(inner, content)
                guard status != 0 else { return }
                guard status > 0 else { throw URLError(.cannotConnectToHost) }
                data = try direct.sealReply(ticket: id, status: status, headers: Self.headers, body: reply)
            }
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
            return
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!, cacheStoragePolicy: .notAllowed)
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

extension Uploader {
    /// At the end of a test. A session keeps its uploader, and a request that hangs ends after a minute or is sent again
    /// after a cancel: without this, it talks into a later test.
    func endOfTest() async {
        isAllowed = false // a link stays: without one, the clock of an app loads the link of a later test
        await withCheckedContinuation { done in cancelAll { done.resume() } }
    }
}

extension AppModel {
    /// The clock of an app that started never ends. Every 30 seconds it would ask the false Mac of a later test, and that
    /// answer lets it send again.
    func endOfTest() async {
        askingTheMac = true
        ways = Ways()
        await uploader?.endOfTest()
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

    func testThroughICloudThereAreFewerAndLargerBundles() {
        func may(_ pages: Int, age: TimeInterval, open: Int = 0, leaving: Bool = false) -> Bool {
            BundlePlan.mayMake(pages: pages, oldest: now.addingTimeInterval(-age), open: open, isLeaving: leaving, isICloud: true, at: now)
        }
        XCTAssertFalse(may(0, age: 900))
        XCTAssertFalse(may(99, age: 299))
        XCTAssertTrue(may(100, age: 0, open: 50), "an answer can take hours, so others do not wait for it")
        XCTAssertTrue(may(1, age: 300, open: 50))
        XCTAssertFalse(may(1, age: 59, leaving: true))
        XCTAssertTrue(may(1, age: 60, open: 50, leaving: true))
        XCTAssertFalse(may(400, age: 900, open: 90))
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
    private var made: MadeUpPages!, uploaders: [Uploader] = [], sessions: [URLSession] = []
    override func setUp() async throws { made = try MadeUpPages() }
    override func tearDown() async throws { for uploader in uploaders { await uploader.endOfTest() } }

    private func until(_ what: () -> Bool) async { for _ in 0..<250 where !what() { try? await Task.sleep(for: .milliseconds(20)) } }

    private func uploader(_ pages: [PendantPageRecord]) throws -> Uploader {
        let uploader = Uploader(journal: Journal(), bundles: made.file("bundles"), makeSession: { [weak self] in
            let session = URLSession(configuration: FakeMac.settings, delegate: $0, delegateQueue: .main)
            self?.sessions.append(session)
            return session
        })
        (uploader.isAllowed, uploader.macIsReady, uploader.link) = (true, true, FakeMac.link)
        var queue = try UploadQueue(file: made.file("confirmed"))
        queue.add(pages)
        uploader.start(ledger: made.ledger, queue: queue, newestPage: nil)
        uploaders.append(uploader)
        return uploader
    }

    func testUnverifiedMacGetsNoBundleAndReconnectionRetries() async throws {
        let calls = Locked(0)
        FakeMac.invalidProof.value = true
        defer { FakeMac.invalidProof.value = false }
        FakeMac.answer = { _, bytes in calls.value += 1; return FakeMac.store(bytes) }
        let pages = try made.pages(0..<300)
        let uploader = try uploader(pages)
        await until { uploader.isPausing && uploader.bundlesWithIOS == 0 }
        XCTAssertTrue(uploader.isPausing)
        XCTAssertEqual(calls.value, 0)
        XCTAssertEqual(uploader.waiting, pages.count)
        FakeMac.invalidProof.value = false
        uploader.startAgain()
        uploader.send()
        await until { uploader.waiting == 0 }
        XCTAssertEqual(uploader.waiting, 0)
        XCTAssertGreaterThan(calls.value, 0)
    }

    func testTheLastPagesAreWithIOSBeforeTheAppIsSuspended() async throws {
        FakeMac.answer = { _, _ in (0, Data()) } // the upload stays open
        let uploader = try uploader(try made.pages(0..<1))
        await until { uploader.send(isLeaving: true); return uploader.bundlesWithIOS == 1 }
        XCTAssertEqual(uploader.bundlesWithIOS, 1)
        await uploader.settled()
        let tasks = try await XCTUnwrap(sessions.last).allTasks
        XCTAssertEqual(tasks.compactMap(\.taskDescription).count, 1, "after this, iOS may suspend the app")
    }

    func testAllPagesAreConfirmedInFewUploads() async throws {
        let pages = try made.pages(0..<900)
        let uploads = Locked(0)
        FakeMac.answer = { request, body in
            uploads.value += 1
            XCTAssertEqual(request.url?.path, "/v1/pages")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-SHA256"), PendantPageLedger.sha256Hex(body))
            return FakeMac.store(body)
        }
        let uploader = try uploader(pages)
        await until { uploader.waiting == 0 && uploader.bundlesWithIOS == 0 }
        XCTAssertEqual(uploader.waiting, 0)
        XCTAssertEqual(uploads.value, 3)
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
        let status = Locked(404)
        let before = UserDefaults.standard.object(forKey: "Phone.lastConfirmed") as? Date
        FakeMac.answer = { _, _ in (status.value, Data(#"{"sha256":"0"}"#.utf8)) }
        for next in [404, 200, 503] {
            status.value = next
            let uploader = try uploader(pages)
            await until { uploader.isPausing }
            XCTAssertTrue(uploader.isPausing, "\(next)")
            XCTAssertEqual(uploader.waiting, 30, "\(next)")
            XCTAssertEqual(uploader.lastConfirmed, before)
        }
    }

    func testBeforeTheMacIsReadyNothingIsSent() async throws {
        let uploads = Locked(0)
        FakeMac.answer = { _, body in uploads.value += 1; return FakeMac.store(body) }
        let uploader = Uploader(journal: Journal(), bundles: made.file("bundles"), makeSession: { URLSession(configuration: FakeMac.settings, delegate: $0, delegateQueue: .main) })
        (uploader.isAllowed, uploader.macIsReady, uploader.link) = (true, false, FakeMac.link)
        var queue = try UploadQueue(file: made.file("confirmed"))
        queue.add(try made.pages(0..<30))
        uploader.start(ledger: made.ledger, queue: queue, newestPage: nil)
        uploaders.append(uploader)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(uploads.value, 0)
        uploader.macAnswered()
        uploader.hurry()
        await until { uploader.waiting == 0 }
        XCTAssertEqual(uploader.waiting, 0)
    }

    private func uploaderWithALog(_ answer: @escaping FakeMac.Answer) async throws -> (Uploader, Journal) {
        FakeMac.answer = answer
        let journal = Journal(), folder = made.file("notes")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        journal.open(folder: folder)
        journal.note("a line")
        let uploader = Uploader(journal: journal, bundles: made.file("bundles"), makeSession: { URLSession(configuration: FakeMac.settings, delegate: $0, delegateQueue: .main) })
        (uploader.isAllowed, uploader.macIsReady, uploader.link) = (true, true, FakeMac.link)
        uploader.start(ledger: made.ledger, queue: try UploadQueue(file: made.file("confirmed")), newestPage: nil)
        uploaders.append(uploader)
        try await Task.sleep(for: .milliseconds(300)) // the list of the uploads of the run before
        return (uploader, journal)
    }

    /// Each failure writes a line, and the line went at once: many times in a second while the app was on the screen.
    func testALogThatTheMacDoesNotTakeWaits() async throws {
        let logs = Locked(0), status = Locked(503)
        let (uploader, journal) = try await uploaderWithALog { _, _ in logs.value += 1; return (status.value, Data()) }
        uploader.sendLog(now: true)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(logs.value, 1)
        uploader.sendLog() // the clock of the app
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(logs.value, 1, "during the pause")
        status.value = 200
        uploader.sendLog(now: true)
        await until { journal.log?.batch() == nil }
        XCTAssertEqual(logs.value, 2, "the person does not wait")
        XCTAssertNil(journal.log?.batch(), "no line is lost")
    }

    /// Through iCloud, each log that went well writes a line too.
    func testALogThatWentWellDoesNotSendTheNextOne() async throws {
        let logs = Locked(0)
        let (uploader, journal) = try await uploaderWithALog { _, _ in logs.value += 1; return (200, Data()) }
        uploader.somethingCame = { journal.note("a line for the answer") }
        uploader.sendLog(now: true)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(logs.value, 1)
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
        let uploads = Locked(0)
        FakeMac.answer = { _, _ in uploads.value += 1; return (422, Data()) }
        let uploader = try uploader(try made.pages(0..<50))
        await until { uploader.isPausing }
        XCTAssertTrue(uploader.isPausing)
        XCTAssertEqual(uploader.waiting, 50)
        XCTAssertLessThan(uploads.value, 30, "four at a time, until single pages are refused")
    }
}
