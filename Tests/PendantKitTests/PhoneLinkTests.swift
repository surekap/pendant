import AVFoundation
import Domain
import Foundation
import XCTest
@testable import PendantKit

private func folder() throws -> URL { try PageFixtures.makeRoot("PhoneLink") }
private let key = String(repeating: "0123456789abcdef", count: 4)

/// Time that only `advance` moves, so that a slow computer changes nothing. All of it runs on the main actor, one piece after
/// the other.
@MainActor
private final class ManualTime {
    private let start = ContinuousClock.now
    private var now: ContinuousClock.Instant
    private var sleepers: [(end: ContinuousClock.Instant, wake: CheckedContinuation<Void, Never>)] = []

    init() { now = start }

    var seconds: TimeInterval { start.duration(to: now) / .seconds(1) }
    /// Nothing waits any more.
    var isQuiet: Bool { sleepers.isEmpty }

    /// With the times of the app.
    func work(_ work: @escaping @MainActor () async -> Bool) -> SpacedWork {
        SpacedWork(settle: 15, interval: 300, retry: 900, now: { self.now },
                   sleep: { seconds in await withCheckedContinuation { self.sleepers.append((self.now + .seconds(seconds), $0)) } }, work: work)
    }

    func advance(_ seconds: TimeInterval) async {
        let end = now + .seconds(seconds)
        await letOthersRun()
        while let next = sleepers.indices.min(by: { sleepers[$0].end < sleepers[$1].end }), sleepers[next].end <= end {
            now = sleepers[next].end
            sleepers.remove(at: next).wake.resume()
            await letOthersRun()
        }
        now = end
    }

    /// Until the work sleeps again: it takes only a few steps, and each of them is in the line of the main actor already.
    private func letOthersRun() async { for _ in 0..<20 { await Task.yield() } }
}

/// A Mac without the app: real pages and a real library in a temporary folder.
private struct TestMac {
    let root: URL
    let pages: PhonePageStore
    final class Counts: @unchecked Sendable { var contacts = 0, bundles = 0, logs: [String] = [], live: [LiveRequest] = [] }
    let counts = Counts()
    var audio: URL?
    var takesLive = true

    init() throws {
        root = try folder()
        pages = try PhonePageStore(libraryFolder: root)
    }

    var handlers: PhoneLinkHandlers {
        PhoneLinkHandlers(
            hello: { [pages] in HelloAnswer(pendantID: try await pages.pendantID(), macCollects: false) },
            pages: { [pages, counts] in counts.bundles += 1; return try await pages.store($0).answer },
            library: { [root] in try PhoneSnapshot.make(root: root, imported: ImportedPages(folder: root), known: $0) },
            audio: { [audio] _ in audio },
            changes: { $0.map { ChangeAnswer(id: $0.id, result: .applied) } },
            log: { [counts] in counts.logs.append($0) },
            contact: { [counts] in counts.contacts += 1 },
            live: takesLive ? { [counts] in counts.live.append($0); return LiveAnswer(taken: $0.chunks.last?.number, stop: false) } : { _ in nil })
    }
}

final class PhoneLinkRouterTests: XCTestCase {
    private func request(_ method: String, _ target: String, body: Data? = nil, headers: [String: String] = [:], key: String = key, to mac: TestMac) async -> HTTPAnswer {
        var all = headers
        all["authorization"] = "Bearer \(key)"
        if let body { all["content-length"] = String(body.count) }
        let head = HTTPRequestHead(method: method, target: target, headers: all), router = PhoneLinkRouter(key: rightKey, handlers: mac.handlers)
        if let refusal = router.refusal(head) { return refusal }
        return await router.answer(head, body: body ?? Data())
    }
    private let rightKey = key

    func testEveryRequestNeedsTheKey() async throws {
        let mac = try TestMac()
        for target in ["/v1/hello", "/v1/library", "/v1/audio/\(UUID())", "/other"] {
            for wrong in ["", "x", String(key.dropLast()) + "0", key + "0", key.uppercased()] {
                let answer = await request("GET", target, key: wrong, to: mac)
                XCTAssertEqual(answer.status, 401)
            }
        }
        let none = PhoneLinkRouter(key: "", handlers: mac.handlers).refusal(HTTPRequestHead(method: "GET", target: "/v1/hello", headers: ["authorization": "Bearer "]))
        XCTAssertEqual(none?.status, 401, "without a key nobody may enter")
        XCTAssertEqual(mac.counts.contacts, 0)
    }

    func testWrongRequests() async throws {
        let mac = try TestMac()
        let body = Data("[]".utf8)
        var statuses: [Int] = []
        statuses.append(await request("GET", "/v1/nothing", to: mac).status)
        statuses.append(await request("PUT", "/v1/pages", body: body, to: mac).status)
        statuses.append(await request("POST", "/v1/pages", to: mac).status)
        statuses.append(await request("POST", "/v1/pages", body: body, to: mac).status)
        statuses.append(await request("POST", "/v1/pages", body: body, headers: ["x-sha256": key], to: mac).status)
        statuses.append(await request("POST", "/v1/pages", body: body, headers: ["x-sha256": PendantPageLedger.sha256Hex(body)], to: mac).status)
        statuses.append(await request("POST", "/v1/pages", headers: ["content-length": "999999999"], to: mac).status)
        statuses.append(await request("POST", "/v1/changes", body: Data("{}".utf8), to: mac).status)
        statuses.append(await request("GET", "/v1/audio/nonsense", to: mac).status)
        statuses.append(await request("GET", "/v1/audio/\(UUID())", to: mac).status)
        XCTAssertEqual(statuses, [404, 404, 400, 400, 422, 422, 413, 400, 404, 404])
    }

    private func live(chunks: Int = 1, codec: String = LiveRequest.opus) throws -> Data {
        try PhoneLink.encoder.encode(LiveRequest(session: UUID(), source: "limitless-pendant", codec: codec, state: .live, chunks: (0..<chunks).map {
            LiveChunk(number: $0, previous: $0 - 1, start: Date(timeIntervalSince1970: 1_800_000_000), samples: 320, packets: [Data([0xF8])])
        }))
    }

    func testLiveAudioReachesTheMacAndIsNoContact() async throws {
        let mac = try TestMac(), answer = await request("POST", "/v1/live", body: try live(chunks: 3), to: mac)
        XCTAssertEqual(answer.status, 200)
        guard case .data(let data) = answer.body else { return XCTFail() }
        XCTAssertEqual(try PhoneLink.decoder.decode(LiveAnswer.self, from: data), LiveAnswer(taken: 2, stop: false))
        XCTAssertEqual(mac.counts.live.first?.chunks.count, 3)
        XCTAssertEqual(mac.counts.contacts, 0, "a contact is written to the settings, and live asks each second")
        XCTAssertEqual(mac.counts.bundles, 0)
    }

    func testLiveNeedsTheKey() async throws {
        let mac = try TestMac(), answer = await request("POST", "/v1/live", body: try live(), key: String(repeating: "b", count: 64), to: mac)
        XCTAssertEqual(answer.status, 401)
        XCTAssertTrue(mac.counts.live.isEmpty)
    }

    func testLiveRequestsThatAreTooLargeOrDamaged() async throws {
        let mac = try TestMac()
        let large = await request("POST", "/v1/live", body: Data(count: 1024 * 1024 + 1), to: mac)
        XCTAssertEqual(large.status, 413)
        for body in [Data("{".utf8), try live(chunks: 21), try live(codec: "pcm")] {
            let answer = await request("POST", "/v1/live", body: body, to: mac)
            XCTAssertEqual(answer.status, 400)
        }
        let wrongMethod = await request("GET", "/v1/live", to: mac)
        XCTAssertEqual(wrongMethod.status, 404)
        XCTAssertTrue(mac.counts.live.isEmpty)
    }

    /// The iPhone then says "Update Chinwaggle on your Mac", as with a Mac app from before live audio.
    func testAMacWithoutLiveAnswers404() async throws {
        var mac = try TestMac()
        mac.takesLive = false
        let answer = await request("POST", "/v1/live", body: try live(), to: mac)
        XCTAssertEqual(answer.status, 404)
    }

    func testHeads() {
        XCTAssertEqual(HTTPRequestHead(Data("GET /v1/hello HTTP/1.1\r\nA-b:  c \r\nX: y:z".utf8)),
                       HTTPRequestHead(method: "GET", target: "/v1/hello", headers: ["a-b": "c", "x": "y:z"]))
        for bad in ["", "GET /", "GET / HTTP/1.0", "GET http://x/ HTTP/1.1", "GET / HTTP/1.1\r\nA: 1\r\na: 2", "GET / HTTP/1.1\r\nno colon", "GET / HTTP/1.1\r\nA : 1"] {
            XCTAssertNil(HTTPRequestHead(Data(bad.utf8)), bad)
        }
        func length(_ headers: [String: String]) -> Int? { HTTPRequestHead(method: "POST", target: "/", headers: headers).contentLength }
        XCTAssertEqual(length(["content-length": "12"]), 12)
        XCTAssertNil(length([:]))
        XCTAssertEqual([length(["content-length": "+1"]), length(["content-length": "-1"]), length(["content-length": ""]), length(["transfer-encoding": "chunked"]),
                        length(["content-length": "1", "transfer-encoding": "chunked"])], [-1, -1, -1, -1, -1])
    }

    func testLibraryAndItsRevision() async throws {
        let mac = try TestMac()
        let empty = await request("GET", "/v1/library", to: mac)
        XCTAssertEqual(empty.status, 200, "a new Mac has no library yet")
        let store = try LocalLibraryStore(rootURL: mac.root)
        let recording = LibraryRecording(title: "A", source: .pendant(deviceName: "Pendant"), speakerNames: ["Speaker 1": "B"], speakerPrints: ["Speaker 1": [1, 2]],
                                         guessedSpeakerLabels: ["Speaker 1", "Speaker 2"])
        try await store.create(recording)
        let answer = await request("GET", "/v1/library", to: mac)
        guard case .data(let data) = answer.body else { return XCTFail("no data") }
        let snapshot = try PhoneLink.decoder.decode(LibrarySnapshot.self, from: data)
        XCTAssertEqual(snapshot.recordings.map(\.id), [recording.id])
        XCTAssertEqual(snapshot.recordings[0].speakerPrints, [:], "voice prints stay on the Mac")
        XCTAssertEqual(answer.headers["ETag"], snapshot.revision)
        let same = await request("GET", "/v1/library", headers: ["if-none-match": snapshot.revision], to: mac)
        XCTAssertEqual(same.status, 304)
        XCTAssertEqual(same.body, .data(Data()))
        try await store.update(id: recording.id) { $0.title = "C" }
        let changed = await request("GET", "/v1/library", headers: ["if-none-match": snapshot.revision], to: mac)
        XCTAssertEqual(changed.status, 200)
    }

    func testAnUnreadableOrMissingLibraryIsNeverAnEmptyOne() async throws {
        let mac = try TestMac()
        let file = mac.root.appendingPathComponent("library.json")
        let gone = await request("GET", "/v1/library", headers: ["if-none-match": "\"old\""], to: mac)
        XCTAssertEqual(gone.status, 503)
        var imported = ImportedPages()
        imported.add(ImportedPages([PendantPageIdentity(deviceID: "d", sessionID: "1", runID: "1", sequence: 0, pageIndex: 0)]))
        try imported.save(in: mac.root)
        let lost = await request("GET", "/v1/library", to: mac)
        XCTAssertEqual(lost.status, 503, "this Mac had a library")
        for content in ["", "broken", #"{"version":2,"recordings":[]}"#] {
            try Data(content.utf8).write(to: file)
            let answer = await request("GET", "/v1/library", to: mac)
            XCTAssertEqual(answer.status, 503, content)
        }
    }
}

final class PhoneLinkServerTests: XCTestCase {
    private final class States: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [PhoneLinkServer.State] = []
        func add(_ state: PhoneLinkServer.State) { lock.withLock { all.append(state) } }
        var last: PhoneLinkServer.State? { lock.withLock { all.last } }
    }
    private final class Address: @unchecked Sendable { var host: String? = "127.0.0.1" }

    private func wait(_ what: String, _ check: () async -> Bool) async throws {
        for _ in 0..<500 { if await check() { return }; try await Task.sleep(for: .milliseconds(10)) }
        XCTFail("waited too long: \(what)")
    }

    private func start(_ mac: TestMac, address: Address = Address(), limits: PhoneLinkServer.Limits = .init(), peers: Bool = true, port wanted: Int = 0, waits: Bool = true,
                       handlers: PhoneLinkHandlers? = nil, answers: (@Sendable (String, Int) async -> Bool)? = nil) async throws -> (PhoneLinkServer, Int, States) {
        let states = States()
        let server = PhoneLinkServer(port: wanted, key: key, handlers: handlers ?? mac.handlers, address: { address.host }, allowsPeer: { peers && $0 == "127.0.0.1" },
                                     limits: limits, answers: answers) { states.add($0) }
        await server.start()
        addTeardownBlock { await server.stop() }
        var port = 0
        if waits { try await wait("start") { if case .listening(_, let found) = await server.state { port = found; return true }; return false } }
        return (server, port, states)
    }

    private func call(_ port: Int, _ method: String, _ path: String, body: Data? = nil, headers: [String: String] = [:], key: String = key, host: String = "127.0.0.1") async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: URL(string: "http://\(host):\(port)\(path)")!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpMethod = method
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await body == nil ? session.data(for: request) : session.upload(for: request, from: body!)
        return (data, response as! HTTPURLResponse)
    }

    func testARealClientOverLoopback() async throws {
        var mac = try TestMac()
        let sound = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 / 7) }), file = mac.root.appendingPathComponent("a.m4a")
        try sound.write(to: file)
        mac.audio = file
        let (_, port, _) = try await start(mac)

        let hello = try PhoneLink.decoder.decode(HelloAnswer.self, from: try await call(port, "GET", "/v1/hello").0)
        XCTAssertEqual(hello.version, 1)
        let id = try await mac.pages.pendantID()
        XCTAssertEqual(hello.pendantID, id)

        let pages = (0..<200).map { index in
            let data = PageFixtures.flashPage(timestamp: 1_760_000_000_000, opus: Data(repeating: UInt8(index), count: 15_000))
            return BundledPage(name: "1/2/\(index)-\(index).raw", sha256: PendantPageLedger.sha256Hex(data), data: data)
        }
        let bundle = try PageBundle.encode(pages), hash = PendantPageLedger.sha256Hex(bundle)
        for _ in 0..<2 {
            let (data, response) = try await call(port, "POST", "/v1/pages", body: bundle, headers: ["X-SHA256": hash])
            XCTAssertEqual(response.statusCode, 200)
            XCTAssertEqual(try PhoneLink.decoder.decode(PagesAnswer.self, from: data).pages.map(\.sha256), pages.map(\.sha256))
        }
        let damaged = try await call(port, "POST", "/v1/pages", body: bundle.dropLast(), headers: ["X-SHA256": hash])
        XCTAssertEqual(damaged.1.statusCode, 422)

        let (audio, response) = try await call(port, "GET", "/v1/audio/\(UUID())")
        XCTAssertEqual(audio, sound)
        XCTAssertEqual(response.value(forHTTPHeaderField: "Content-Type"), "audio/mp4")
        XCTAssertEqual(response.value(forHTTPHeaderField: "Content-Length"), String(sound.count))

        let (library, first) = try await call(port, "GET", "/v1/library")
        let tag = try XCTUnwrap(first.value(forHTTPHeaderField: "ETag"))
        XCTAssertEqual(try PhoneLink.decoder.decode(LibrarySnapshot.self, from: library).revision, tag)
        let same = try await call(port, "GET", "/v1/library", headers: ["If-None-Match": tag])
        XCTAssertEqual(same.1.statusCode, 304)

        let log = try await call(port, "POST", "/v1/log", body: Data("event".utf8))
        XCTAssertEqual(log.1.statusCode, 200)
        XCTAssertEqual(mac.counts.logs, ["event"])
    }

    /// The first night: the iPhone sends 1,600 pages again, and the Mac has 1,500 of them.
    @MainActor
    func testTheFirstLoadOverLoopbackGivesOneImport() async throws {
        let mac = try TestMac()
        let pages = (0..<1_600).map { index in
            let data = PageFixtures.flashPage(timestamp: 1_760_000_000_000 + UInt64(index) * 1_500, opus: Data(repeating: UInt8(index % 251), count: 4_000))
            return BundledPage(name: "1/2/\(index)-\(index).raw", sha256: PendantPageLedger.sha256Hex(data), data: data)
        }
        func bundles(_ pages: [BundledPage]) throws -> [(Data, [BundledPage])] {
            var rest = pages[...], made: [(Data, [BundledPage])] = []
            while !rest.isEmpty {
                let part = Array(rest.prefix(PageBundle.count(thatFits: rest.map(\.data.count))))
                made.append((try PageBundle.encode(part), part))
                rest = rest.dropFirst(part.count)
            }
            return made
        }
        for (bundle, _) in try bundles(Array(pages.prefix(1_500))) { _ = try await mac.pages.store(bundle) }

        var imports = 0
        let time = ManualTime(), work = time.work { imports += 1; return true }
        var handlers = mac.handlers
        handlers.pages = { [store = mac.pages] bundle in
            let result = try await store.store(bundle)
            if result.newPages > 0 { await work.request() }
            return result.answer
        }
        let server = PhoneLinkServer(port: 0, key: key, handlers: handlers, address: { "127.0.0.1" }, allowsPeer: { _ in true })
        await server.start()
        addTeardownBlock { await server.stop() }
        var port = 0
        try await wait("start") { if case .listening(_, let found) = await server.state { port = found; return true }; return false }
        // Two times: an answer can get lost on the way.
        for _ in 0..<2 {
            for (bundle, sent) in try bundles(pages) {
                let (data, response) = try await call(port, "POST", "/v1/pages", body: bundle, headers: ["X-SHA256": PendantPageLedger.sha256Hex(bundle)])
                XCTAssertEqual(response.statusCode, 200)
                XCTAssertEqual(try PhoneLink.decoder.decode(PagesAnswer.self, from: data).pages, sent.map { PageAnswer(name: $0.name, sha256: $0.sha256) })
            }
        }
        XCTAssertEqual(imports, 0)
        await time.advance(5_000)
        XCTAssertEqual(imports, 1)
        XCTAssertEqual(try PendantPageLedger(rootURL: mac.root.appendingPathComponent("RawPageVault")).recordCount, 1_600)
    }

    /// The answer must come, and not a broken connection, although the whole body is on its way.
    func testRefusalsReachTheClient() async throws {
        let mac = try TestMac()
        let (_, port, _) = try await start(mac)
        let wrong = try await call(port, "POST", "/v1/pages", body: Data(count: 3_000_000), key: String(repeating: "0", count: 64))
        XCTAssertEqual(wrong.1.statusCode, 401)
        let large = try await call(port, "POST", "/v1/pages", body: Data(count: PhoneLink.maximumBodyBytes + 1))
        XCTAssertEqual(large.1.statusCode, 413)
        XCTAssertEqual(mac.counts.bundles, 0)
    }

    func testOtherPeersAndTooManyConnectionsAreTurnedAway() async throws {
        let mac = try TestMac()
        let (_, closed, _) = try await start(mac, peers: false)
        do { _ = try await call(closed, "GET", "/v1/hello"); XCTFail("answered") } catch {}

        var limits = PhoneLinkServer.Limits()
        limits.connections = 2
        limits.head = 1.5
        let (server, port, _) = try await start(mac, limits: limits)
        var silent: [FileHandle] = []
        for _ in 0..<4 { silent.append(try connect(port)) }
        try await wait("the limit") { await server.openConnections == 2 }
        // They do not keep the iPhone out, and are closed after a while.
        let hello = try await call(port, "GET", "/v1/hello")
        XCTAssertEqual(hello.1.statusCode, 200)
        try await wait("silent connections to end") { await server.openConnections == 0 }
        withExtendedLifetime(silent) {}
    }

    func testPlacesForRequestsWithTheKey() async throws {
        let mac = try TestMac(), (opened, gate) = AsyncStream.makeStream(of: Void.self)
        var limits = PhoneLinkServer.Limits(), handlers = mac.handlers
        limits.connections = 1
        handlers.log = { [counts = mac.counts] text in
            counts.logs.append(text)
            for await _ in opened {} // until the gate opens
        }
        let (server, port, _) = try await start(mac, limits: limits, handlers: handlers)
        async let slow = call(port, "POST", "/v1/log", body: Data("x".utf8))
        try await wait("the slow request") { !mac.counts.logs.isEmpty }
        let busy = try await call(port, "GET", "/v1/hello")
        XCTAssertEqual(busy.1.statusCode, 503)
        gate.finish()
        let done = try await slow
        XCTAssertEqual(done.1.statusCode, 200)
        try await wait("the end") { await server.openConnections == 0 }
        let after = try await call(port, "GET", "/v1/hello")
        XCTAssertEqual(after.1.statusCode, 200)
    }

    func testWorkThatTakesTooLongGivesItsPlaceBack() async throws {
        let mac = try TestMac(), (opened, gate) = AsyncStream.makeStream(of: Void.self)
        var limits = PhoneLinkServer.Limits(), handlers = mac.handlers
        limits.work = 0.2
        handlers.log = { _ in for await _ in opened {} }
        let (server, port, _) = try await start(mac, limits: limits, handlers: handlers)
        let late = try await call(port, "POST", "/v1/log", body: Data("x".utf8))
        XCTAssertEqual(late.1.statusCode, 503)
        try await wait("the end") { await server.openConnections == 0 }
        gate.finish()
    }

    func testTheServerAsksItself() async throws {
        let mac = try TestMac()
        var limits = PhoneLinkServer.Limits()
        limits.addressCheck = 0.02
        let (server, port, states) = try await start(mac, limits: limits)
        try await Task.sleep(for: .milliseconds(500))
        let made = await server.listenersMade
        XCTAssertEqual(made, 1)
        XCTAssertEqual(mac.counts.contacts, 0, "this is no contact from the iPhone")
        XCTAssertEqual(states.last, .listening(host: "127.0.0.1", port: port))
    }

    func testAListenerThatDoesNotAnswerIsMadeAgain() async throws {
        final class Answers: @unchecked Sendable { var list = [true, false, true, false, false], asked = 0 }
        let mac = try TestMac(), answers = Answers(), (opened, gate) = AsyncStream.makeStream(of: Void.self)
        var limits = PhoneLinkServer.Limits()
        limits.addressCheck = 0.1
        let (server, _, states) = try await start(mac, limits: limits) { _, _ in
            answers.asked += 1
            if answers.asked == 5 { for await _ in opened {} } // the second failure in a row waits for the test
            return answers.list.isEmpty ? true : answers.list.removeFirst()
        }
        try await wait("the fifth check") { answers.asked == 5 }
        let before = await server.listenersMade
        XCTAssertEqual(before, 1, "one failure is not enough")
        gate.finish()
        try await wait("a new listener") { await server.listenersMade == 2 }
        guard case .listening(_, let port) = states.last else { return XCTFail("not listening") }
        let hello = try await call(port, "GET", "/v1/hello")
        XCTAssertEqual(hello.1.statusCode, 200)
    }

    /// The port must be free as soon as `stop` returns, also with connections that are open.
    func testStopRenewAndABusyPort() async throws {
        let mac = try TestMac()
        let (first, port, _) = try await start(mac)
        let silent = try connect(port)
        try await wait("the connection") { await first.openConnections == 1 }
        let other = try await start(mac, port: port, waits: false)
        try await wait("the busy port") { other.2.last == .failed("Another program uses the port") }
        await other.0.stop()
        await first.stop()
        XCTAssertEqual(try silent.readToEnd() ?? Data(), Data(), "the connection ended")
        await first.start()
        let stopped = await first.state
        XCTAssertEqual(stopped, .stopped, "a stopped server stays stopped")

        let (second, same, _) = try await start(mac, port: port)
        XCTAssertEqual(same, port)
        await second.renew()
        try await wait("the new listener") { await second.listenersMade == 2 }
        let hello = try await call(port, "GET", "/v1/hello")
        XCTAssertEqual(hello.1.statusCode, 200)
    }

    func testABrokenConnectionAndASlowOneDoNoHarm() async throws {
        var mac = try TestMac()
        let file = mac.root.appendingPathComponent("a.m4a")
        try Data(count: 20_000_000).write(to: file)
        mac.audio = file
        let (server, port, _) = try await start(mac)
        let request = Data("GET /v1/audio/\(UUID()) HTTP/1.1\r\nAuthorization: Bearer \(key)\r\n\r\n".utf8)
        for _ in 0..<5 {
            let gone = try connect(port)
            try gone.write(contentsOf: request)
            _ = try gone.read(upToCount: 1_000)
            try gone.close() // with most of the file not read
        }
        try await wait("the broken ones to end") { await server.openConnections == 0 }

        let slow = try connect(port)
        for byte in Data("GET /v1/hello HTTP/1.1\r\nAuthorization: Bearer \(key)\r\n\r\n".utf8) { try slow.write(contentsOf: [byte]); usleep(500) }
        let answer = try slow.readToEnd() ?? Data()
        XCTAssertTrue(String(decoding: answer, as: UTF8.self).hasPrefix("HTTP/1.1 200 OK"))
    }

    /// Loopback does not show everything: a listener of Network.framework works there, and not on a Tailscale address.
    func testOnTheRealTailscaleAddress() async throws {
        guard let host = TailscaleAddress.current() else { throw XCTSkip("Tailscale is not connected") }
        let mac = try TestMac()
        var limits = PhoneLinkServer.Limits()
        limits.addressCheck = 0.1
        let states = States()
        let server = PhoneLinkServer(port: 0, key: key, handlers: mac.handlers, address: { TailscaleAddress.current() }, allowsPeer: { PhoneLinkCode.isTailscale($0) },
                                     limits: limits) { states.add($0) }
        await server.start()
        addTeardownBlock { await server.stop() }
        try await wait("start") { if case .listening = states.last { return true }; return false }
        guard case .listening(_, let port) = states.last else { return }
        let hello = try await call(port, "GET", "/v1/hello", host: host)
        XCTAssertEqual(hello.1.statusCode, 200)
        let large = try await call(port, "POST", "/v1/pages", body: Data(count: 4_000_000), headers: ["X-SHA256": key], host: host)
        XCTAssertEqual(large.1.statusCode, 422)
        try await Task.sleep(for: .seconds(1))
        let made = await server.listenersMade
        XCTAssertEqual(made, 1, "the check of the server by itself works here too")
        do { _ = try await call(port, "GET", "/v1/hello"); XCTFail("it must not answer on 127.0.0.1") } catch {}
    }

    func testFollowsTheAddressAndStops() async throws {
        let mac = try TestMac(), address = Address()
        var limits = PhoneLinkServer.Limits()
        limits.addressCheck = 0.05
        let (server, port, states) = try await start(mac, address: address, limits: limits)
        address.host = nil
        try await wait("Tailscale off") { states.last == .waitingForAddress }
        do { _ = try await call(port, "GET", "/v1/hello"); XCTFail("answered") } catch {}
        address.host = "127.0.0.1"
        try await wait("Tailscale on") { if case .listening = states.last { return true }; return false }
        await server.stop()
        XCTAssertEqual(states.last, .stopped)
        guard case .stopped = await server.state else { return XCTFail("not stopped") }
    }

    private func connect(_ port: Int) throws -> FileHandle {
        let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard result == 0 else { throw POSIXError(.ECONNREFUSED) }
        return FileHandle(fileDescriptor: socket, closeOnDealloc: true)
    }
}

final class PhoneLinkSettingsTests: XCTestCase {
    func testRemovingCodeLeavesOnlyTheIndependentlyEnabledRoute() {
        let both = PhoneRoutes(tailscale: true, iCloud: true)
        XCTAssertEqual(both.label, "Tailscale and iCloud")
        XCTAssertEqual(both.removingCode(stopBoth: false).label, "iCloud")
        XCTAssertEqual(both.removingCode(stopBoth: true).label, "Off")
        XCTAssertEqual(PhoneRoutes(tailscale: true, iCloud: false).removingCode(stopBoth: false).label, "Off")
    }

    func testCollectorAndPort() throws {
        let name = "PhoneLinkTests-\(UUID().uuidString)", defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        XCTAssertEqual(PendantCollector.load(from: defaults), .mac)
        XCTAssertEqual(PendantCollector.port(from: defaults), 8765)
        for text in ["iPhone", "iphone"] { defaults.set(text, forKey: "Pendant.collector"); XCTAssertEqual(PendantCollector.load(from: defaults), .iPhone) }
        PendantCollector.mac.save(to: defaults)
        XCTAssertEqual(PendantCollector.load(from: defaults), .mac)
        defaults.set(9_000, forKey: "Pendant.phoneLinkPort")
        XCTAssertEqual(PendantCollector.port(from: defaults), 9_000)
    }

    func testKeyFile() throws {
        let root = try folder(), keys = PhoneLinkKeyFile(libraryFolder: root), file = root.appendingPathComponent("phone-link.key")
        XCTAssertNil(try keys.load())
        // As receiver.py writes it, and with permissions that are too wide.
        XCTAssertTrue(FileManager.default.createFile(atPath: file.path, contents: Data((key + "\n").utf8), attributes: [.posixPermissions: 0o644]))
        XCTAssertEqual(try keys.load(), key)
        func mode() throws -> Int? { (try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)?.intValue }
        XCTAssertEqual(try mode(), 0o600)
        let new = PhoneLinkCode.newKey()
        try keys.save(new)
        XCTAssertEqual(try keys.load(), new)
        XCTAssertEqual(try mode(), 0o600)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["phone-link.key"])
        try Data("short".utf8).write(to: file)
        XCTAssertThrowsError(try keys.load())
        try keys.remove()
        try keys.remove()
        XCTAssertNil(try keys.load())
    }

    func testContact() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let noon = Date(timeIntervalSince1970: 1_760_011_200)
        var contact = PhoneContact()
        contact.note(newPages: 3, at: noon, calendar: calendar)
        contact.note(newPages: 2, at: noon.addingTimeInterval(60), calendar: calendar)
        contact.note(at: noon.addingTimeInterval(120), calendar: calendar)
        XCTAssertEqual(contact.last, noon.addingTimeInterval(120))
        XCTAssertEqual(contact.lastPages, noon.addingTimeInterval(60))
        XCTAssertEqual(contact.pagesToday(now: noon, calendar: calendar), 5)
        XCTAssertEqual(contact.pagesToday(now: noon.addingTimeInterval(86_400), calendar: calendar), 0)
        contact.note(newPages: 1, at: noon.addingTimeInterval(86_400), calendar: calendar)
        XCTAssertEqual(contact.pagesToday(now: noon.addingTimeInterval(86_400), calendar: calendar), 1)
    }

    func testLogFile() throws {
        let root = try folder().appendingPathComponent("Logs"), log = PhoneLogFile(folder: root, maximumBytes: 20)
        try log.append("one\u{1B}[0m\ttwo")
        try log.append("a longer line than the limit\n")
        let file = root.appendingPathComponent("iphone.log")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "one[0m\ttwo\na longer line than the limit\n")
        DispatchQueue.concurrentPerform(iterations: 40) { _ in try? PhoneLogFile(folder: root, maximumBytes: 20).append("at the same time") }
        XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).isEmpty)
        try log.append(String(repeating: "x", count: 30))
        try log.append("new")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "new\n")
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path + ".old"))
    }

    // MARK: SpacedWork, with the times of the app

    @MainActor
    func testManyRequestsGiveOneRunAndOneMoreAtTheEnd() async {
        let time = ManualTime()
        var runs: [TimeInterval] = []
        let work = time.work { runs.append(time.seconds); return true }
        for _ in 0..<10 { work.request(); await time.advance(10) } // the last one at 90 seconds
        XCTAssertEqual(runs, [], "more may come")
        await time.advance(50)
        XCTAssertEqual(runs, [120], "one run for all, after the quiet time")
        work.request()
        await time.advance(269)
        XCTAssertEqual(runs, [120], "not two in one interval")
        await time.advance(100)
        XCTAssertEqual(runs, [120, 435], "one more after the last request")
        await time.advance(5_000)
        XCTAssertEqual(runs, [120, 435])
        XCTAssertTrue(time.isQuiet)
    }

    @MainActor
    func testRequestsThatNeverStopDoNotHoldTheWorkForEver() async {
        let time = ManualTime()
        var runs: [TimeInterval] = []
        let work = time.work { runs.append(time.seconds); return true }
        for _ in 0..<299 { work.request(); await time.advance(1) }
        XCTAssertEqual(runs, [])
        for _ in 0..<2_000 { work.request(); await time.advance(1) }
        XCTAssertEqual(runs.first, 300, "at the latest after one interval")
        XCTAssertGreaterThan(runs.count, 2)
        XCTAssertTrue(zip(runs, runs.dropFirst()).allSatisfy { $1 - $0 >= 300 }, "never two in one interval: \(runs)")
        await time.advance(5_000)
        XCTAssertTrue(time.isQuiet)
    }

    @MainActor
    func testFailedWorkRunsAgain() async {
        let time = ManualTime()
        var runs: [TimeInterval] = []
        let work = time.work { runs.append(time.seconds); return runs.count == 3 }
        work.request()
        await time.advance(5_000)
        XCTAssertEqual(runs, [15, 930, 1_845], "15 minutes and the quiet time between them, until it works")
        XCTAssertTrue(time.isQuiet)
    }

    func testOneAtATime() async {
        final class Count: @unchecked Sendable { var now = 0, most = 0 }
        let count = Count(), line = OneAtATime()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<20 {
                group.addTask { await line.run { count.now += 1; count.most = max(count.most, count.now); try? await Task.sleep(for: .milliseconds(2)); count.now -= 1 } }
            }
        }
        XCTAssertEqual(count.most, 1)
    }
}

final class PhoneAudioCacheTests: XCTestCase {
    private func sound(_ url: URL, seconds: Double, rate: Double = 16_000, channels: AVAudioChannelCount = 1) throws {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: channels, interleaved: false))
        let file = try AVAudioFile(forWriting: url, settings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: channels,
                                                               AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false])
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(rate * seconds)))
        buffer.frameLength = buffer.frameCapacity
        // Only in the last channel, so that a copy of the first one alone would be silent.
        for frame in 0..<Int(buffer.frameLength) { buffer.floatChannelData![Int(channels) - 1][frame] = sin(Float(frame) * 0.1) * 0.5 }
        try file.write(from: buffer)
    }

    func testMakesSmallMonoAACOneTime() async throws {
        let root = try folder(), source = root.appendingPathComponent("audio.wav")
        try sound(source, seconds: 20, rate: 48_000, channels: 2)
        let cache = PhoneAudioCache(libraryFolder: root), recording = LibraryRecording(title: "", source: .pendant(deviceName: ""), mediaRelativePath: "audio.wav")
        let copy = try await cache.copy(of: source, for: recording)
        XCTAssertEqual(copy.deletingLastPathComponent().lastPathComponent, "PhoneAudio")
        let file = try AVAudioFile(forReading: copy)
        XCTAssertEqual(file.fileFormat.channelCount, 1)
        XCTAssertEqual(file.fileFormat.settings[AVFormatIDKey] as? UInt32, kAudioFormatMPEG4AAC)
        XCTAssertEqual(Double(file.length) / 48_000, 20, accuracy: 0.2)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 48_000))
        try file.read(into: buffer)
        XCTAssertGreaterThan((10_000..<40_000).map { abs(buffer.floatChannelData![0][$0]) }.max() ?? 0, 0.1, "both channels are in it")
        XCTAssertLessThan(try Data(contentsOf: copy).count, 250_000)
        let inode = try FileManager.default.attributesOfItem(atPath: copy.path)[.systemFileNumber] as? Int
        let again = try await cache.copy(of: source, for: recording)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: again.path)[.systemFileNumber] as? Int, inode)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted(), ["PhoneAudio", "audio.wav"])

        await cache.removeAll(except: [recording])
        XCTAssertTrue(FileManager.default.fileExists(atPath: copy.path))
        await cache.removeAll(except: [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
    }

    func testTheCacheHasALimitAndANewAudioReplacesTheOld() async throws {
        let root = try folder(), source = root.appendingPathComponent("audio.wav")
        try sound(source, seconds: 5)
        let cache = PhoneAudioCache(libraryFolder: root, maximumBytes: 1)
        var recording = LibraryRecording(title: "", source: .pendant(deviceName: ""), mediaRelativePath: "audio.wav")
        _ = try await cache.copy(of: source, for: recording)
        recording.mediaRelativePath = "other.wav"
        let second = try await cache.copy(of: source, for: recording)
        let third = try await cache.copy(of: source, for: LibraryRecording(title: "", source: .pendant(deviceName: "")))
        XCTAssertNotEqual(second, third)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("PhoneAudio").path), [third.lastPathComponent])
    }

    func testAFileThatIsNoSoundThrows() async throws {
        let root = try folder(), source = root.appendingPathComponent("audio.wav")
        try Data("no sound".utf8).write(to: source)
        let cache = PhoneAudioCache(libraryFolder: root)
        do { _ = try await cache.copy(of: source, for: LibraryRecording(title: "", source: .pendant(deviceName: ""))); XCTFail("made") } catch {}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("PhoneAudio").path), [])
    }
}

// Exercise the inner HTTP router in isolation in the existing socket tests.
extension PhoneLinkServer {
    init(port: Int, key: String, handlers: PhoneLinkHandlers, address: @escaping @Sendable () -> String?, allowsPeer: @escaping @Sendable (String) -> Bool,
         limits: Limits = Limits(), answers: (@Sendable (String, Int) async -> Bool)? = nil, onState: @escaping @Sendable (State) -> Void = { _ in }) {
        self.init(port: port, router: PhoneLinkRouter(key: key, handlers: handlers), address: address, allowsPeer: allowsPeer, limits: limits,
                  answers: answers ?? { host, port in await PhoneLinkConnection.selfCheck(host: host, port: port, limit: limits.selfCheck, expecting: "HTTP/1.1 ") }, onState: onState)
    }
}

extension PhoneLinkServerTests {
    func testDirectLinkVerifiesPeerAndReplyAndRejectsReplays() async throws {
        let mac = try TestMac(), address = Address()
        let port = States()
        let router = DirectLinkRouter(key: key, handlers: mac.handlers, address: { address.host }, port: {
            if case .listening(_, let value) = port.last { return value }
            return 0
        })
        let server = PhoneLinkServer(port: 0, router: router, address: { "127.0.0.1" }, allowsPeer: { $0 == "127.0.0.1" },
                                     limits: .init(), answers: { _, _ in true }, onState: { port.add($0) })
        await server.start()
        addTeardownBlock { await server.stop() }
        try await wait("secure router") { if case .listening = port.last { return true }; return false }
        guard case .listening(_, let number) = port.last else { return XCTFail() }
        let code = PhoneLinkCode(host: "127.0.0.1", port: number, key: key)
        let link = try DirectLink(code), session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let request = URLRequest(url: URL(string: "http://127.0.0.1:\(number)/v1/hello")!)
        let unknown = HTTPRequestHead(method: "POST", target: "/v2/send/\(UUID())", headers: ["content-length": "4000000"])
        XCTAssertEqual(router.refusal(unknown)?.status, 401)
        let old = try await call(number, "GET", "/v1/hello")
        XCTAssertEqual(old.1.statusCode, 503, "an old iPhone app sets pages aside after 400")
        let oldPages = HTTPRequestHead(method: "POST", target: "/v1/pages", headers: ["content-length": "4000", "authorization": "Bearer \(key)"])
        XCTAssertEqual(router.refusal(oldPages)?.status, 503)
        XCTAssertEqual(router.refusal(HTTPRequestHead(method: "GET", target: "/other", headers: [:]))?.status, 400)
        XCTAssertEqual(mac.counts.contacts + mac.counts.bundles, 0)
        let secret = Data("private test payload".utf8)
        let upload = try await link.prepare(request, body: secret, session: session)
        XCTAssertNil(upload.request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(upload.body.range(of: secret))
        let good = try await link.prepare(request, body: Data(), session: session)
        let (bytes, response) = try await session.upload(for: good.request, from: good.body)
        let answer = try link.response(original: good.request, data: bytes, response: response)
        XCTAssertEqual(answer.1.statusCode, 200)
        XCTAssertNoThrow(try PhoneLink.decoder.decode(HelloAnswer.self, from: answer.0))
        XCTAssertThrowsError(try link.response(original: good.request, data: answer.0, response: response))
        XCTAssertThrowsError(try link.response(original: upload.request, data: bytes, response: response))
        let replay = try await session.upload(for: good.request, from: good.body)
        XCTAssertEqual((replay.1 as? HTTPURLResponse)?.statusCode, 401)
        for destination in [nil, "100.64.0.2"] as [String?] {
            address.host = destination
            do {
                _ = try await link.prepare(request, body: secret, session: session)
                XCTFail("Unverified peer received an upload")
            } catch {}
        }
        address.host = code.host
        let restored = try await link.exchange(request, body: Data(), session: session)
        XCTAssertEqual(restored.1.statusCode, 200)
    }
}
