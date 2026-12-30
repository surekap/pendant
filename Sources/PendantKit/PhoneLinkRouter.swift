import Domain
import Foundation

/// The first part of an HTTP request. Names of headers are in small letters.
struct HTTPRequestHead: Equatable, Sendable {
    static let maximumBytes = 16 * 1024
    var method: String
    var target: String
    var headers: [String: String]

    /// `data` ends before the empty line. Nil for anything that is not HTTP/1.1, and for a header that came two times:
    /// two readers could take different ones.
    init?(_ data: Data) {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        let lines = text.components(separatedBy: "\r\n")
        let parts = lines[0].components(separatedBy: " ")
        guard parts.count == 3, parts[2] == "HTTP/1.1", parts[1].hasPrefix("/") else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":"), colon != line.startIndex else { return nil }
            let name = line[..<colon].lowercased()
            guard !name.contains(where: { $0 == " " || $0 == "\t" }), headers[name] == nil else { return nil }
            headers[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        (method, target, self.headers) = (parts[0], parts[1], headers)
    }

    init(method: String, target: String, headers: [String: String] = [:]) { (self.method, self.target, self.headers) = (method, target, headers) }

    /// Nil when there is none. -1 when it is wrong.
    var contentLength: Int? {
        guard let text = headers["content-length"] else { return headers["transfer-encoding"] == nil ? nil : -1 }
        guard headers["transfer-encoding"] == nil, (1...12).contains(text.utf8.count), text.utf8.allSatisfy({ (48...57).contains($0) }) else { return -1 }
        return Int(text) ?? -1
    }
}

struct HTTPAnswer: Equatable, Sendable {
    enum Body: Equatable, Sendable { case data(Data), file(URL) }
    var status: Int
    var headers: [String: String] = [:]
    var body: Body = .data(Data())

    static func json(_ value: some Encodable, status: Int = 200, headers: [String: String] = [:]) -> HTTPAnswer {
        guard let data = try? PhoneLink.encoder.encode(value) else { return .problem(503, "The answer could not be made.") }
        return HTTPAnswer(status: status, headers: headers.merging(["Content-Type": "application/json"]) { $1 }, body: .data(data))
    }

    static func problem(_ status: Int, _ text: String) -> HTTPAnswer { json(["error": text], status: status) }

    static func reason(_ status: Int) -> String {
        [200: "OK", 202: "Accepted", 304: "Not Modified", 400: "Bad Request", 401: "Unauthorized", 403: "Forbidden", 404: "Not Found",
         405: "Method Not Allowed", 409: "Conflict", 410: "Gone", 413: "Content Too Large", 422: "Unprocessable Content", 503: "Service Unavailable"][status] ?? "Error"
    }
}

/// What one server answers, without the network.
protocol HTTPRouter: Sendable {
    /// Looked at before the body is read. Nil: read `contentLength` bytes and call `answer`.
    func refusal(_ head: HTTPRequestHead) -> HTTPAnswer?
    func answer(_ head: HTTPRequestHead, body: Data) async -> HTTPAnswer
    /// For what the server itself finds.
    func problem(_ status: Int, _ text: String) -> HTTPAnswer
}

/// What the Mac app does for `/v1/recordings`: sound parts and originals of all devices.
public struct RecordingHandlers: Sendable {
    public var states: @Sendable () async throws -> RecordingStates
    /// Throws `PageBundleError` for a bundle that is not whole.
    public var store: @Sendable (Data) async throws -> PagesAnswer
    /// A person deleted these on the iPhone. Also for recordings that never came.
    public var delete: @Sendable ([UUID]) async throws -> Void
    /// A person wants recordings back whose rows are gone without a deletion.
    public var importAgain: @Sendable ([UUID]) async throws -> Void

    public init(states: @escaping @Sendable () async throws -> RecordingStates, store: @escaping @Sendable (Data) async throws -> PagesAnswer,
                delete: @escaping @Sendable ([UUID]) async throws -> Void, importAgain: @escaping @Sendable ([UUID]) async throws -> Void) {
        (self.states, self.store, self.delete, self.importAgain) = (states, store, delete, importAgain)
    }
}

/// What the Mac app does for each request. An error that is thrown becomes 503, "try again".
public struct PhoneLinkHandlers: Sendable {
    public var hello: @Sendable () async throws -> HelloAnswer
    /// Throws `PageBundleError` for a bundle that is not whole.
    public var pages: @Sendable (Data) async throws -> PagesAnswer
    /// Gets the revision that the iPhone has, and returns nil when that is the newest one.
    public var library: @Sendable (String?) async throws -> LibrarySnapshot?
    /// Nil when the recording has no audio.
    public var audio: @Sendable (UUID) async throws -> URL?
    public var changes: @Sendable ([PhoneChange]) async throws -> [ChangeAnswer]
    public var log: @Sendable (String) async throws -> Void
    /// Called for each request with the right key, except live audio, which comes each second.
    public var contact: @Sendable () -> Void
    /// Live audio. Nil: this Mac does not take it.
    public var live: @Sendable (LiveRequest) async -> LiveAnswer?
    /// Nil: this Mac has no inbox.
    public var recordings: RecordingHandlers?
    /// Tools and skills that the person ticked for the assistant. Nil: this Mac offers none.
    public var assistant: (@Sendable () async throws -> AssistantOffer)?

    public init(hello: @escaping @Sendable () async throws -> HelloAnswer, pages: @escaping @Sendable (Data) async throws -> PagesAnswer,
                library: @escaping @Sendable (String?) async throws -> LibrarySnapshot?, audio: @escaping @Sendable (UUID) async throws -> URL?,
                changes: @escaping @Sendable ([PhoneChange]) async throws -> [ChangeAnswer], log: @escaping @Sendable (String) async throws -> Void,
                contact: @escaping @Sendable () -> Void, live: @escaping @Sendable (LiveRequest) async -> LiveAnswer? = { _ in nil },
                recordings: RecordingHandlers? = nil, assistant: (@Sendable () async throws -> AssistantOffer)? = nil) {
        (self.hello, self.pages, self.library, self.audio, self.changes, self.log, self.contact, self.live) = (hello, pages, library, audio, changes, log, contact, live)
        (self.recordings, self.assistant) = (recordings, assistant)
    }
}

/// The wire contract, without the network.
struct PhoneLinkRouter: HTTPRouter {
    /// The Mac asks itself, only to see that the server answers.
    static let selfCheckHeader = "x-self-check"

    let key: String
    let handlers: PhoneLinkHandlers

    func problem(_ status: Int, _ text: String) -> HTTPAnswer { .problem(status, text) }

    func refusal(_ head: HTTPRequestHead) -> HTTPAnswer? {
        guard isAuthorized(head) else { return .problem(401, "The key is wrong.") }
        let limit: Int
        switch (head.method, head.target) {
        case ("GET", "/v1/hello"), ("GET", "/v1/library"): limit = 0
        case ("GET", let target) where target.hasPrefix("/v1/audio/"): limit = 0
        case ("POST", "/v1/pages"), ("POST", "/v1/changes"): limit = PhoneLink.maximumBodyBytes
        case ("POST", "/v1/log"): limit = PhoneLink.maximumLogBytes
        case ("POST", "/v1/live"): limit = LiveLimits.bodyBytes
        // Without an inbox it is 404 before the body comes.
        case ("GET", "/v1/recordings") where handlers.recordings != nil: limit = 0
        case ("GET", "/v1/assistant") where handlers.assistant != nil: limit = 0
        case ("POST", "/v1/recordings"), ("POST", "/v1/recordings/delete"), ("POST", "/v1/recordings/import-again"):
            guard handlers.recordings != nil else { return .problem(404, "There is nothing here.") }
            limit = PhoneLink.maximumBodyBytes
        default: return .problem(404, "There is nothing here.")
        }
        guard let length = head.contentLength ?? (head.method == "GET" ? 0 : nil), length >= 0 else { return .problem(400, "Content-Length is missing or wrong.") }
        return length <= limit ? nil : .problem(413, "The request is too large.")
    }

    func answer(_ head: HTTPRequestHead, body: Data) async -> HTTPAnswer {
        if head.headers[Self.selfCheckHeader] != nil, head.target == "/v1/hello" { return .json([String: String]()) }
        if head.target == "/v1/live" {
            guard let request = try? PhoneLink.decoder.decode(LiveRequest.self, from: body), request.isValid else { return .problem(400, "The live audio could not be read.") }
            return await handlers.live(request).map { .json($0) } ?? .problem(404, "There is nothing here.")
        }
        handlers.contact()
        do {
            if head.target.hasPrefix("/v1/recordings"), let recordings = handlers.recordings { return try await answer(head, body, recordings) }
            if head.target == "/v1/assistant", let assistant = handlers.assistant { return .json(try await assistant()) }
            switch (head.method, head.target) {
            case ("GET", "/v1/hello"):
                return .json(try await handlers.hello())
            case ("GET", "/v1/library"):
                let known = head.headers["if-none-match"].map { $0.hasPrefix("W/") ? String($0.dropFirst(2)) : $0 }
                guard let snapshot = try await handlers.library(known) else { return HTTPAnswer(status: 304, headers: ["ETag": known ?? ""]) }
                return .json(snapshot, headers: ["ETag": snapshot.revision])
            case ("GET", _):
                guard let id = UUID(uuidString: String(head.target.dropFirst("/v1/audio/".count))), let file = try await handlers.audio(id) else {
                    return .problem(404, "There is no audio.")
                }
                return HTTPAnswer(status: 200, headers: ["Content-Type": "audio/mp4"], body: .file(file))
            case ("POST", "/v1/pages"):
                return try await store(head, body, handlers.pages)
            case ("POST", "/v1/changes"):
                guard let changes = try? PhoneLink.decoder.decode([PhoneChange].self, from: body) else { return .problem(400, "The changes could not be read.") }
                guard changes.count <= PhoneLink.maximumChanges else { return .problem(413, "There are too many changes.") }
                return .json(try await handlers.changes(changes))
            default:
                try await handlers.log(String(decoding: body, as: UTF8.self))
                return .json([String: String]())
            }
        } catch {
            return .problem(503, "The Mac cannot do this now. Try again later.")
        }
    }

    private func store(_ head: HTTPRequestHead, _ body: Data, _ store: (Data) async throws -> PagesAnswer) async throws -> HTTPAnswer {
        guard let hash = head.headers["x-sha256"], hash.utf8.count == 64 else { return .problem(400, "X-SHA256 is missing.") }
        guard PendantPageLedger.sha256Hex(body) == hash.lowercased() else { return .problem(422, "The hash does not match.") }
        do { return .json(try await store(body)) } catch let error as PageBundleError {
            return error == .damaged ? .problem(422, "The bundle is damaged.") : .problem(413, "The bundle is too large.")
        }
    }

    private func answer(_ head: HTTPRequestHead, _ body: Data, _ recordings: RecordingHandlers) async throws -> HTTPAnswer {
        if head.method == "GET" { return .json(try await recordings.states()) }
        if head.target == "/v1/recordings" { return try await store(head, body, recordings.store) }
        guard let ids = try? PhoneLink.decoder.decode(RecordingIDs.self, from: body).ids else { return .problem(400, "The request could not be read.") }
        if head.target == "/v1/recordings/delete" { try await recordings.delete(ids) } else { try await recordings.importAgain(ids) }
        return .json([String: String]())
    }

    /// Takes the same time for each wrong key of the right length.
    private func isAuthorized(_ head: HTTPRequestHead) -> Bool {
        let given = Array((head.headers["authorization"] ?? "").utf8), right = Array("Bearer \(key)".utf8)
        guard PhoneLinkCode.isKey(key), given.count == right.count else { return false }
        return zip(given, right).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}

/// The log that the iPhone sends. One file, and the one before it.
public struct PhoneLogFile: Sendable {
    public static let fileName = "iphone.log"
    private let folder: URL
    private let maximumBytes: Int
    /// Two requests at the same time must not both put the old log away.
    private static let lock = NSLock()

    public init(folder: URL, maximumBytes: Int = 5_000_000) {
        self.folder = folder
        self.maximumBytes = maximumBytes
    }

    public func append(_ text: String) throws {
        var text = String(String.UnicodeScalarView(text.unicodeScalars.filter { scalar in
            scalar == "\n" || scalar == "\t" || !(scalar.properties.generalCategory == .control || scalar == "\u{2028}" || scalar == "\u{2029}")
        }))
        if !text.isEmpty, !text.hasSuffix("\n") { text += "\n" }
        Self.lock.lock()
        defer { Self.lock.unlock() }
        let fm = FileManager.default, file = folder.appendingPathComponent(Self.fileName)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        if let size = (try? fm.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.intValue, size > maximumBytes {
            let old = file.appendingPathExtension("old")
            try? fm.removeItem(at: old)
            try fm.moveItem(at: file, to: old)
        }
        if !fm.fileExists(atPath: file.path) { _ = fm.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600]) }
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
        try handle.synchronize()
    }
}
