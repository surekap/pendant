import Domain
import Foundation
import XCTest
@testable import PendantKit

/// The whole gateway over a real connection on 127.0.0.1, with a made-up library.
final class GatewayServerTests: XCTestCase {
    private struct Answer {
        let status: Int, headers: [String: String], body: Data
        var json: [String: Any] { (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:] }
        var code: String? { (json["error"] as? [String: Any])?["code"] as? String }
        var changes: [[String: Any]] { json["changes"] as? [[String: Any]] ?? [] }
        var types: [String] { changes.compactMap { $0["type"] as? String } }
        var cursor: String { json["cursor"] as? String ?? "" }
    }

    private final class Work: @unchecked Sendable {
        private let lock = NSLock()
        private var body: (@Sendable (UUID) async throws -> URL?) = { _ in nil }
        func set(_ new: @escaping @Sendable (UUID) async throws -> URL?) { lock.withLock { body = new } }
        func run(_ id: UUID) async throws -> URL? { try await lock.withLock { body }(id) }
    }

    private var root: URL!
    private var store: LocalLibraryStore!
    private var clients: GatewayClients!
    private var service: GatewayService!
    private var server: PhoneLinkServer!
    private var port = 0
    private var token = ""
    private var app: GatewayClient!
    private let audio = Work()
    private let old = Date(timeIntervalSinceNow: -86_400)

    override func setUp() async throws {
        root = try PageFixtures.makeRoot("Gateway")
        store = try LocalLibraryStore(rootURL: root)
        port = try await Self.freePort()
        try await start()
        (app, token) = try clients.add(name: "App", scopes: Set(GatewayScope.allCases))
    }

    override func tearDown() async throws {
        await server.stop()
        try? FileManager.default.removeItem(at: root)
    }

    private static func freePort() async throws -> Int {
        let listener = try PhoneListener(host: "127.0.0.1", port: 0, onConnection: { _, _ in }, onEnd: { _ in })
        await listener.close()
        return listener.port
    }

    private func start(limits: PhoneLinkServer.Limits = PhoneLinkServer.Limits()) async throws {
        clients = GatewayClients(root: root)
        service = GatewayService(root: root, clients: clients) { [audio] in try await audio.run($0) }
        server = PhoneLinkServer.gateway(port: port, service: service, clients: clients, limits: limits) { _ in }
        await server.start()
        for _ in 0..<200 where await server.state != .listening(host: "127.0.0.1", port: port) { try await Task.sleep(for: .milliseconds(10)) }
        let state = await server.state
        XCTAssertEqual(state, .listening(host: "127.0.0.1", port: port))
    }

    private func send(_ method: String, _ target: String, _ body: Data? = nil, token: String? = nil, headers: [String: String] = [:]) async throws -> Answer {
        var all = ["Host": "127.0.0.1:\(port)", "Authorization": "Bearer \(token ?? self.token)"].merging(headers) { $1 }
        if token == "" { all["Authorization"] = nil }
        if let body { all["Content-Length"] = String(body.count) }
        let text = "\(method) \(target) HTTP/1.1\r\n" + all.filter { !$0.value.isEmpty }.map { "\($0.key): \($0.value)\r\n" }.joined() + "\r\n"
        let socket = try await PhoneSocket.connect(host: "127.0.0.1", port: port, within: 5)
        try await socket.send(Data(text.utf8) + (body ?? Data()), within: 5)
        var data = Data()
        while let part = try? await socket.receive(within: 20), !part.isEmpty { data.append(part) }
        await socket.close()
        let end = try XCTUnwrap(data.range(of: Data("\r\n\r\n".utf8)), "no answer")
        let lines = String(decoding: data[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let found = lines.dropFirst().map { $0.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) } }
        return Answer(status: Int(lines[0].split(separator: " ")[1]) ?? 0, headers: Dictionary(uniqueKeysWithValues: found.map { ($0[0].lowercased(), $0[1]) }), body: Data(data[end.upperBound...]))
    }
    private func get(_ target: String) async throws -> Answer { try await send("GET", target) }

    @discardableResult
    private func add(_ title: String, private isPrivate: Bool = false, change: (inout LibraryRecording) -> Void = { _ in }) async throws -> LibraryRecording {
        var recording = LibraryRecording(title: title, source: .imported, mediaRelativePath: "MacCapture/a.m4a", startedAt: old, createdAt: old, processingState: .ready,
                                         transcriptSegments: [TranscriptSegment(startTime: 0, endTime: 1, text: "text of \(title)")])
        recording.setPrivate(isPrivate)
        change(&recording)
        return try await store.create(recording)
    }

    // MARK: - Each request

    func testHelloItemsAndDevices() async throws {
        let one = try await add("One")
        let hello = try await get("/v2/hello")
        XCTAssertEqual(hello.status, 200)
        XCTAssertEqual(hello.json["contract"] as? Int, 2)
        XCTAssertEqual(hello.json["libraryId"] as? String, clients.libraryID.uuidString)
        XCTAssertEqual(hello.json["scopes"] as? [String], GatewayScope.allCases.map(\.rawValue))
        XCTAssertEqual(hello.headers["cache-control"], "no-store")
        let changes = try await get("/v2/changes")
        XCTAssertEqual(changes.types, ["item.transcribed"])
        let item = try await get("/v2/items/\(one.id.uuidString.lowercased())")
        XCTAssertEqual(item.json["title"] as? String, "One")
        XCTAssertEqual(item.json["revision"] as? Int, changes.changes[0]["revision"] as? Int)
        XCTAssertNotNil(item.json["transcript"])

        try PendantIDStore(folder: root).saveForTests("secret-id")
        try await service.note(GatewayContacts(pendantContact: old, phoneContact: old))
        let devices = try await get("/v2/devices").json["devices"] as? [[String: Any]] ?? []
        XCTAssertEqual(devices.compactMap { $0["kind"] as? String }, ["mac", "pendant", "iphone"])
        XCTAssertTrue(devices[1]["connected"] is NSNull)
        XCTAssertEqual(devices[1]["lastContact"] as? String, old.ISO8601Format())
        XCTAssertFalse("\(devices)".contains("secret-id"))
        let events = try await get("/v2/changes?since=\(changes.cursor)")
        XCTAssertEqual(events.types, ["device.connected", "device.updated", "device.updated"])
        let state = await server.state
        XCTAssertEqual(state, .listening(host: "127.0.0.1", port: port))
        XCTAssertNotNil(clients.client(app.id)?.lastContact)
    }

    func testEachScope() async throws {
        let one = try await add("One")
        let few = try clients.add(name: "Few", scopes: []).token
        let item = try await send("GET", "/v2/items/\(one.id)", token: few)
        XCTAssertEqual(item.status, 200)
        XCTAssertNil(item.json["transcript"])
        for target in ["/v2/items/\(one.id)/audio", "/v2/devices"] {
            let answer = try await send("GET", target, token: few)
            XCTAssertEqual(answer.status, 403, target)
            XCTAssertEqual(answer.code, "forbidden")
        }
        let mcp = try await send("POST", "/mcp", Data("{}".utf8), token: few)
        XCTAssertEqual(mcp.status, 403)
        try await service.note(GatewayContacts())
        let changes = try await send("GET", "/v2/changes", token: few)
        XCTAssertEqual(changes.types, ["item.transcribed"], "no devices")
    }

    func testWhatIsRefused() async throws {
        let one = try await add("One")
        for headers in [["Origin": "http://example.com"], ["Origin": "null"], ["Host": "example.com"], ["Host": "127.0.0.1"], ["Host": "127.0.0.1:1"], ["Host": ""]] {
            let answer = try await send("GET", "/v2/hello", headers: headers)
            XCTAssertEqual(answer.status, 403, "\(headers)")
            let ask = try await send("POST", "/v2/connect", Data(#"{"name":"A","scopes":[]}"#.utf8), token: "", headers: headers)
            XCTAssertEqual(ask.status, 403)
        }
        XCTAssertNil(clients.pending())
        let localhost = try await send("GET", "/v2/hello", headers: ["Host": "localhost:\(port)"])
        XCTAssertEqual(localhost.status, 200)
        for wrong in ["", "x", String(repeating: "0", count: 64)] {
            for target in ["/v2/hello", "/v2/changes", "/v2/items/\(one.id)", "/v2/items/\(one.id)/audio", "/v2/devices"] {
                let answer = try await send("GET", target, token: wrong)
                XCTAssertEqual(answer.status, 401, target)
                XCTAssertEqual(answer.headers["www-authenticate"], "Bearer")
            }
            let mcp = try await send("POST", "/mcp", Data("{}".utf8), token: wrong)
            XCTAssertEqual(mcp.status, 401)
        }
        let cases: [(String, String, Data?, Int)] = [
            ("GET", "/", nil, 404), ("GET", "/v2", nil, 404), ("GET", "/v1/library", nil, 404), ("GET", "/v2/items/x", nil, 404), ("GET", "/v2/items/\(UUID())", nil, 404),
            ("GET", "/v2/items/\(one.id)/other", nil, 404), ("POST", "/v2/hello", Data(), 405), ("DELETE", "/v2/items/\(one.id)", nil, 405), ("GET", "/mcp", nil, 405),
            ("GET", "/v2/changes?limit=x", nil, 400), ("GET", "/v2/changes?wait=-1", nil, 400), ("POST", "/mcp", nil, 400),
            ("GET", "/v2/changes?since=x", nil, 410), ("GET", "/v2/changes?since=abc.1", nil, 410), ("GET", "/v2/hello", Data("a".utf8), 413)
        ]
        for (method, target, body, status) in cases {
            let answer = try await send(method, target, body)
            XCTAssertEqual(answer.status, status, "\(method) \(target)")
            XCTAssertNotNil(answer.code)
        }
    }

    func testAPrivateItemIsAsIfItWasNotThere() async throws {
        let hidden = try await add("Hidden", private: true), shared = try await add("Shared")
        audio.set { [root] _ in root!.appendingPathComponent("library.json") }
        let missing = try await get("/v2/items/\(UUID())")
        for target in ["/v2/items/\(hidden.id)", "/v2/items/\(hidden.id)/audio"] {
            let answer = try await get(target)
            XCTAssertEqual(answer.status, 404)
            XCTAssertEqual(answer.body, missing.body)
        }
        let first = try await get("/v2/changes")
        XCTAssertEqual(first.changes.compactMap { $0["id"] as? String }, [shared.id.uuidString])
        try await store.setPrivate(true, id: shared.id, root: root)
        let gone = try await get("/v2/items/\(shared.id)")
        XCTAssertEqual(gone.status, 404)
        let next = try await get("/v2/changes?since=\(first.cursor)")
        XCTAssertEqual(next.types, ["item.removed"])
        XCTAssertEqual(Set(next.changes[0].keys), ["type", "id", "revision", "changedAt"])
    }

    func testTheAudio() async throws {
        let one = try await add("One"), silent = try await add("Silent") { $0.mediaRelativePath = nil }
        let copy = root.appendingPathComponent("copy.m4a")
        try Data(repeating: 7, count: 200_000).write(to: copy)
        let none = try await get("/v2/items/\(one.id)/audio")
        XCTAssertEqual(none.status, 404)
        audio.set { _ in copy }
        let answer = try await get("/v2/items/\(one.id)/audio")
        XCTAssertEqual(answer.status, 200)
        XCTAssertEqual(answer.headers["content-type"], "audio/mp4")
        XCTAssertEqual(answer.body.count, 200_000)
        let other = try await get("/v2/items/\(silent.id)/audio")
        XCTAssertEqual(other.status, 404)
        audio.set { _ in throw CocoaError(.fileReadUnknown) }
        let broken = try await get("/v2/items/\(one.id)/audio")
        XCTAssertEqual(broken.status, 503)
    }

    /// Review focus 1: the owner marks the recording while the Mac makes the copy.
    func testAMarkWhileTheAudioIsMade() async throws {
        let one = try await add("One")
        let store = store!, root = root!
        audio.set { id in
            try await store.setPrivate(true, id: id, root: root)
            return root.appendingPathComponent("library.json")
        }
        let answer = try await get("/v2/items/\(one.id)/audio")
        XCTAssertEqual(answer.status, 404)
        audio.set { [clients, app] _ in try clients!.remove(app!.id); return root.appendingPathComponent("library.json") }
        let two = try await add("Two")
        let removed = try await get("/v2/items/\(two.id)/audio")
        XCTAssertEqual(removed.status, 401)
    }

    /// The first part of a cut keeps its ID. The old copy still has the sound of the part that is gone.
    func testACutWhileTheAudioIsMade() async throws {
        let one = try await add("One")
        let store = store!, long = root.appendingPathComponent("long.m4a"), short = root.appendingPathComponent("short.m4a")
        try Data("long".utf8).write(to: long)
        try Data("short".utf8).write(to: short)
        audio.set { id in
            guard await store.recording(id: id)?.mediaRelativePath == "MacCapture/a.m4a" else { return short }
            try await store.update(id: id) { $0.mediaRelativePath = "MacCapture/b.m4a" }
            return long
        }
        let answer = try await get("/v2/items/\(one.id)/audio")
        XCTAssertEqual(answer.body, Data("short".utf8))
    }

    /// A row whose audio went into a private recording still has its old text.
    func testTheMCPLeavesOutARowThatWasMergedIntoAPrivateOne() async throws {
        let holder = try await add("Holder"), leftover = try await add("Leftover"), other = try await add("Other")
        try MergedRecordings(root: root).add(leftover.id, into: holder.id)
        func found() async throws -> String {
            String(decoding: try await send("POST", "/mcp", Data(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"search_recordings","arguments":{}}}"#.utf8)).body, as: UTF8.self)
        }
        var text = try await found()
        XCTAssertTrue(text.contains(leftover.id.uuidString), "as before")
        try await store.setPrivate(true, id: holder.id, root: root)
        text = try await found()
        XCTAssertFalse(text.contains(leftover.id.uuidString))
        XCTAssertTrue(text.contains(other.id.uuidString))
        try Data("{".utf8).write(to: root.appendingPathComponent(MergedRecordings.fileName))
        let unreadable = TranscriptTools(root: root.resolvingSymlinksInPath(), access: .everything)
        XCTAssertThrowsError(try unreadable.call("search_recordings", arguments: [:]))
    }

    func testReadersOfARecordingThatNobodyReadCostNothing() async throws {
        let one = try await add("One")
        let readers = await service.readers(of: one.id)
        XCTAssertEqual(readers, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(GatewayService.ledgerName).path))
    }

    func testALibraryThatCannotBeRead() async throws {
        let one = try await add("One")
        let first = try await get("/v2/changes")
        let file = root.appendingPathComponent("library.json"), good = try Data(contentsOf: file)
        for bad in [Data("{".utf8), nil] {
            try FileManager.default.removeItem(at: file)
            if let bad { try bad.write(to: file) }
            for target in ["/v2/changes", "/v2/changes?since=\(first.cursor)", "/v2/items/\(one.id)", "/v2/items/\(one.id)/audio"] {
                let answer = try await get(target)
                XCTAssertEqual(answer.status, 503, target)
                XCTAssertEqual(answer.code, "unavailable")
            }
            if bad == nil { try good.write(to: file) }
        }
        let merges = root.appendingPathComponent(MergedRecordings.fileName)
        try Data("{".utf8).write(to: merges)
        let answer = try await get("/v2/changes")
        XCTAssertEqual(answer.status, 503)
        try FileManager.default.removeItem(at: merges)
        let after = try await get("/v2/changes?since=\(first.cursor)")
        XCTAssertEqual(after.status, 200)
        XCTAssertEqual(after.types, [], "nothing looked deleted")
    }

    // MARK: - Waiting

    func testWait() async throws {
        let one = try await add("One")
        let cursor = try await get("/v2/changes").cursor
        let begin = ContinuousClock.now
        let quiet = try await get("/v2/changes?since=\(cursor)&wait=1")
        XCTAssertEqual(quiet.types, [])
        XCTAssertEqual(quiet.cursor, cursor)
        XCTAssertGreaterThan(ContinuousClock.now - begin, .milliseconds(900))
        async let waiting = get("/v2/changes?since=\(cursor)&wait=15")
        try await Task.sleep(for: .milliseconds(300))
        try await store.update(id: one.id) { $0.title = "New" }
        let changed = try await waiting
        XCTAssertEqual(changed.types, ["item.updated"])
        XCTAssertLessThan(ContinuousClock.now - begin, .seconds(8))
    }

    /// Review focus 1 and 2.
    func testAMarkAndARemovalOfTheClientWhileItWaits() async throws {
        let one = try await add("One"), two = try await add("Two", private: true)
        let cursor = try await get("/v2/changes").cursor
        async let waiting = get("/v2/changes?since=\(cursor)&wait=15")
        try await Task.sleep(for: .milliseconds(300))
        try await store.setPrivate(true, id: one.id, root: root)
        try await store.update(id: two.id) { $0.title = "Changed" }
        let marked = try await waiting
        XCTAssertEqual(marked.types, ["item.removed"])
        XCTAssertFalse(String(decoding: marked.body, as: UTF8.self).contains(two.id.uuidString))
        async let next = get("/v2/changes?since=\(marked.cursor)&wait=15")
        try await Task.sleep(for: .milliseconds(300))
        try clients.remove(app.id)
        let removed = try await next
        XCTAssertEqual(removed.status, 401)
    }

    func testANewWaitEndsTheOldOne() async throws {
        try await add("One")
        let cursor = try await get("/v2/changes").cursor
        let begin = ContinuousClock.now
        async let first = get("/v2/changes?since=\(cursor)&wait=15")
        try await Task.sleep(for: .milliseconds(300))
        async let second = get("/v2/changes?since=\(cursor)&wait=3")
        let ended = try await first
        XCTAssertEqual(ended.status, 200)
        XCTAssertLessThan(ContinuousClock.now - begin, .seconds(3))
        _ = try await second
        XCTAssertGreaterThan(ContinuousClock.now - begin, .seconds(3))
    }

    func testTooManyRequests() async throws {
        await server.stop()
        var limits = PhoneLinkServer.Limits()
        limits.connections = 2
        try await start(limits: limits)
        try await add("One")
        let others = try (0..<2).map { try clients.add(name: "\($0)", scopes: []).token }
        let cursor = try await get("/v2/changes").cursor
        async let one = send("GET", "/v2/changes?since=\(cursor)&wait=2", token: others[0])
        async let two = send("GET", "/v2/changes?since=\(cursor)&wait=2", token: others[1])
        try await Task.sleep(for: .milliseconds(500))
        let busy = try await get("/v2/hello")
        XCTAssertEqual(busy.status, 503)
        XCTAssertEqual(busy.code, "unavailable", "in the form of this contract")
        let statuses = try await [one.status, two.status]
        XCTAssertEqual(statuses, [200, 200])
        let free = try await get("/v2/hello")
        XCTAssertEqual(free.status, 200)
    }

    func testABusyPort() async throws {
        let state = Box()
        let second = PhoneLinkServer.gateway(port: port, service: service, clients: clients) { state.set($0) }
        await second.start()
        for _ in 0..<100 where state.value == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(state.value, .failed("Another program uses the port"))
        await second.stop()
    }
    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var state: PhoneLinkServer.State?
        var value: PhoneLinkServer.State? { lock.withLock { state } }
        func set(_ new: PhoneLinkServer.State) { lock.withLock { state = new } }
    }

    // MARK: - Connect and MCP

    func testConnect() async throws {
        func ask(_ text: String, token: String = "") async throws -> Answer { try await send("POST", "/v2/connect", Data(text.utf8), token: token) }
        for bad in ["", "{}", #"{"name":"A"}"#, #"{"name":"  ","scopes":[]}"#, #"{"name":"A","scopes":["all"]}"#] {
            let answer = try await ask(bad)
            XCTAssertEqual(answer.status, 400, bad)
        }
        let asked = try await ask(#"{"name":"Secondbrain","scopes":["items.read","transcripts.read"]}"#)
        XCTAssertEqual(asked.status, 202)
        let id = try XCTUnwrap(asked.json["id"] as? String), request = try XCTUnwrap(clients.pending())
        XCTAssertEqual(asked.json["code"] as? String, request.code)
        XCTAssertNil(asked.json["token"])
        let other = try await ask(#"{"name":"Other","scopes":[]}"#)
        XCTAssertEqual(other.status, 503)
        var decision = try await send("GET", "/v2/connect/\(id)", token: "")
        XCTAssertEqual(decision.status, 202)
        XCTAssertEqual(decision.json["status"] as? String, "waiting")
        XCTAssertTrue(clients.decide(id, allow: request.scopes))
        decision = try await send("GET", "/v2/connect/\(id)", token: "")
        XCTAssertEqual(decision.json["status"] as? String, "allowed")
        let new = try XCTUnwrap(decision.json["token"] as? String)
        let hello = try await send("GET", "/v2/hello", token: new)
        XCTAssertEqual(hello.json["scopes"] as? [String], ["items.read", "transcripts.read"])
        decision = try await send("GET", "/v2/connect/\(id)", token: "")
        XCTAssertEqual(decision.status, 404, "one time")

        let more = try await ask(#"{"name":"","scopes":["notes.read"]}"#, token: new)
        XCTAssertTrue(clients.decide(try XCTUnwrap(more.json["id"] as? String), allow: nil))
        decision = try await send("GET", "/v2/connect/\(more.json["id"] ?? "")", token: "")
        XCTAssertEqual(decision.json["status"] as? String, "denied")
        let wrong = try await ask(#"{"name":"A","scopes":[]}"#, token: "x")
        XCTAssertEqual(wrong.status, 401)
    }

    func testMCP() async throws {
        let one = try await add("One"), hidden = try await add("Hidden", private: true)
        func call(_ text: String, headers: [String: String] = [:]) async throws -> Answer { try await send("POST", "/mcp", Data(text.utf8), headers: headers) }
        let start = try await call(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}"#)
        XCTAssertEqual((start.json["result"] as? [String: Any])?["protocolVersion"] as? String, "2025-11-25")
        let notification = try await call(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        XCTAssertEqual(notification.status, 202)
        XCTAssertEqual(notification.body, Data())
        let search = #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"search_recordings","arguments":{}}}"#
        XCTAssertFalse(MCPAccess.load(in: root).enabled, "the switch of the helper does not count here")
        let found = try await call(search, headers: ["MCP-Protocol-Version": "2025-11-25"])
        let text = String(decoding: found.body, as: UTF8.self)
        XCTAssertTrue(text.contains(one.id.uuidString))
        XCTAssertFalse(text.contains(hidden.id.uuidString))
        let direct = try await call(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"get_transcript","arguments":{"recordingId":"\#(hidden.id)"}}}"#)
        XCTAssertTrue(String(decoding: direct.body, as: UTF8.self).contains("Recording unavailable"))
        let version = try await call(search, headers: ["MCP-Protocol-Version": "1999-01-01"])
        XCTAssertEqual(version.status, 400)
        let broken = try await call("{")
        XCTAssertEqual((broken.json["error"] as? [String: Any])?["code"] as? Int, -32700)

        try await store.setPrivate(true, id: one.id, root: root)
        let readers = await service.readers(of: one.id)
        XCTAssertEqual(readers.map(\.name), ["App"])
        XCTAssertEqual(readers.map(\.request), [.cannot], "it uses only the MCP")
        let gone = try await call(search)
        XCTAssertFalse(String(decoding: gone.body, as: UTF8.self).contains(one.id.uuidString))
    }

    func testTheReadersOfAPrivateItem() async throws {
        let one = try await add("One")
        let cursor = try await get("/v2/changes").cursor
        _ = try await get("/v2/items/\(one.id)")
        try await store.setPrivate(true, id: one.id, root: root)
        var readers = await service.readers(of: one.id)
        XCTAssertEqual(readers.map(\.request), [.notYet])
        let removal = try await get("/v2/changes?since=\(cursor)")
        readers = await service.readers(of: one.id)
        XCTAssertEqual(readers.map(\.request), [.notYet], "it has the answer, but did not say that it saved it")
        _ = try await get("/v2/changes?since=\(removal.cursor)")
        readers = await service.readers(of: one.id)
        XCTAssertEqual(readers.map(\.request), [.got])
    }

    /// The Pendant can still add audio. The text goes out later, without any change in the library.
    func testTheTextComesWhenTheAudioRests() async throws {
        let rests = Date().addingTimeInterval(LibraryExport.settleTime * -1 + 3)
        try await add("One") { $0.audioChangedAt = rests }
        let first = try await get("/v2/changes")
        XCTAssertEqual(first.types, ["item.stored"])
        let next = try await get("/v2/changes?since=\(first.cursor)&wait=15")
        XCTAssertEqual(next.types, ["item.transcribed"])
    }

    // MARK: - A client as in section 9 of the design

    private final class Copy {
        var items: [String: (revision: Int, title: String, text: String?)] = [:]
        var cursor: String?
        var token: String?
    }

    /// `twice`: each step is done again, as after a crash.
    private func catchUp(_ copy: Copy, twice: Bool = false) async throws {
        var listed: Set<String>? = copy.cursor == nil ? [] : nil
        while true {
            let page = try await send("GET", "/v2/changes?limit=2" + (copy.cursor.map { "&since=\($0)" } ?? ""), token: copy.token)
            if page.status == 410 { (copy.cursor, listed) = (nil, []); continue }
            XCTAssertEqual(page.status, 200)
            for change in page.changes + (twice ? page.changes : []) {
                let id = try XCTUnwrap(change["id"] as? String), type = try XCTUnwrap(change["type"] as? String)
                guard type.hasPrefix("item.") else { continue }
                if type == "item.merged" || type == "item.removed" { copy.items[id] = nil; continue }
                listed?.insert(id)
                let item = try await send("GET", "/v2/items/\(id)", token: copy.token)
                guard item.status == 200 else { copy.items[id] = nil; continue }
                let revision = try XCTUnwrap(item.json["revision"] as? Int)
                guard revision >= copy.items[id]?.revision ?? 0 else { continue }
                let lines = (item.json["transcript"] as? [String: Any])?["lines"] as? [[String: Any]]
                copy.items[id] = (revision, item.json["title"] as? String ?? "", lines?.compactMap { $0["text"] as? String }.joined() ?? copy.items[id]?.text)
            }
            copy.cursor = page.cursor
            guard page.json["more"] as? Bool == true else { break }
        }
        if let listed { copy.items = copy.items.filter { listed.contains($0.key) } }
    }

    /// More scopes give no new revision. The client reads from the start, and removes what is not in that list.
    func testASampleClientThatGetsMoreScopes() async throws {
        let one = try await add("1"), two = try await add("2")
        let copy = Copy(), few = try clients.add(name: "Few", scopes: [])
        copy.token = few.token
        try await catchUp(copy)
        XCTAssertEqual(copy.items.values.compactMap(\.text), [])
        let request = try clients.ask(name: "", scopes: [.transcripts], token: few.token)
        XCTAssertTrue(clients.decide(request.id, allow: request.scopes))
        _ = try clients.answer(request.id)
        try await store.setPrivate(true, id: one.id, root: root)
        copy.cursor = nil
        try await catchUp(copy)
        XCTAssertEqual(Set(copy.items.keys), [two.id.uuidString])
        await check(copy)
    }

    private func check(_ copy: Copy, line: UInt = #line) async {
        let library = await store.recordings().filter { !$0.isPrivate }
        XCTAssertEqual(copy.items.mapValues(\.title), Dictionary(uniqueKeysWithValues: library.map { ($0.id.uuidString, $0.title) }), line: line)
        for one in library where one.processingState == .ready { XCTAssertEqual(copy.items[one.id.uuidString]?.text, one.transcriptSegments.map(\.text).joined(), line: line) }
    }

    func testASampleClientEndsWithTheItemsOfTheLibrary() async throws {
        var all: [LibraryRecording] = []
        for n in 0..<7 { all.append(try await add("\(n)", private: n == 6)) }
        let steady = Copy(), late = Copy(), twice = Copy()
        for copy in [steady, late, twice] { try await catchUp(copy); await check(copy) }

        func step(_ body: () async throws -> Void) async throws {
            try await body()
            try await catchUp(steady)
            await check(steady)
            try await catchUp(twice, twice: true)
            await check(twice)
        }
        try await step { try await store.update(id: all[0].id) { $0.title = "New" } }
        try await step { // a merge, in the order of the app
            try await store.update(id: all[1].id) { $0.transcriptSegments += all[2].transcriptSegments }
            _ = try await MergedRecordings(root: root).finishMerge([all[2].id], into: all[1].id, store: store)
        }
        try await step { try await store.delete(id: all[3].id) }
        try await step { try await store.setPrivate(true, id: all[4].id, root: root) }
        try await step { try await store.setPrivate(false, id: all[6].id, root: root) }
        try await step { try await store.update(id: all[5].id) { $0.markAudioChanged() } }
        XCTAssertEqual(steady.items[all[5].id.uuidString]?.text, "text of 5", "it keeps the text while that changes")
        try await step { try await store.setPrivate(false, id: all[4].id, root: root); try await add("8") }

        // The Mac starts again and the row file is gone. Meanwhile one was deleted.
        await server.stop()
        try FileManager.default.removeItem(at: root.appendingPathComponent(GatewayService.ledgerName))
        try await store.delete(id: all[0].id)
        try await start()
        for copy in [steady, late, twice] { try await catchUp(copy); await check(copy) }
        // The same library, and the app starts again: no new revision.
        let before = try await get("/v2/changes")
        await server.stop()
        try await start()
        let after = try await get("/v2/changes")
        XCTAssertEqual(before.body, after.body)
    }
}

private extension PendantIDStore {
    func saveForTests(_ id: String) throws { _ = try resolve(vaultIDs: [], connected: id) }
}
