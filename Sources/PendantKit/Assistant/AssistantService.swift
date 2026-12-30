import Foundation

/// What a service needs to answer. Both services get the same.
public struct AssistantRequest: Sendable {
    public var model: String
    public var instructions: String
    public var items: [AssistantItem]
    public var tools: [AssistantToolSpec]
    /// The search of the service itself.
    public var searchesWeb: Bool

    public init(model: String, instructions: String, items: [AssistantItem], tools: [AssistantToolSpec] = [], searchesWeb: Bool = false) {
        (self.model, self.instructions, self.items, self.tools, self.searchesWeb) = (model, instructions, items, tools, searchesWeb)
    }
}

/// One step of a session, in order. Steps are only added at the end: a service can refuse a history that was changed.
public enum AssistantItem: Codable, Equatable, Sendable {
    /// `pictures`: JPEG.
    case question(String, pictures: [Data])
    /// What the service said, in its own words. It goes back unchanged, and only to the same service.
    case replay([JSONValue])
    case results([AssistantResult])
}

public struct AssistantToolSpec: Codable, Equatable, Sendable {
    /// Letters, digits, "_" and "-", 64 at most.
    public var name: String
    public var description: String
    public var schema: JSONValue
    public init(name: String, description: String, schema: JSONValue) { (self.name, self.description, self.schema) = (name, description, schema) }
}

public struct AssistantCall: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    /// Nil: the service sent something that is not JSON.
    public var arguments: JSONValue?
    public init(id: String, name: String, arguments: JSONValue?) { (self.id, self.name, self.arguments) = (id, name, arguments) }
}

public struct AssistantResult: Codable, Equatable, Sendable {
    public var callID: String
    public var text: String
    public var isError: Bool
    public init(callID: String, text: String, isError: Bool = false) { (self.callID, self.text, self.isError) = (callID, text, isError) }
}

public enum AssistantEvent: Equatable, Sendable {
    case text(String)
    /// The service searches the web by itself.
    case webSearch(String)
    /// Always the last one. A stream without it was cut off. The calls are here, because no call may run before the end.
    case ended(AssistantEnd, calls: [AssistantCall], replay: [JSONValue])
}

public enum AssistantEnd: String, Codable, Sendable {
    case answer, tools
    /// The service made a pause. The same history again lets it go on.
    case goesOn
    case refused, tooLong
}

public protocol AssistantService: Sendable {
    func answer(_ request: AssistantRequest) -> AsyncThrowingStream<AssistantEvent, any Error>
    /// All that takes time before a request can go, such as a new token. The last check comes after it.
    func prepare() async throws
}

public extension AssistantService {
    func prepare() async throws {}
}

/// Why there is no answer, or only a part of it.
public enum AssistantProblem: Error, Equatable, Sendable {
    case noInternet, notSignedIn, limitReached, notPermitted, busy
    /// The answer stopped in the middle.
    case cut
    case tooSlow
    /// A recording that this session used is private or deleted now, or the person took a permission back.
    case withdrawn
    case unreadable
    /// The session is longer than the service can take.
    case full
    case failed(Int)

    /// The kind only: the text of an error can have parts of the question.
    public var kind: String {
        switch self {
        case .noInternet: "no-internet"
        case .notSignedIn: "not-signed-in"
        case .limitReached: "limit"
        case .notPermitted: "not-permitted"
        case .busy: "busy"
        case .cut: "cut"
        case .tooSlow: "too-slow"
        case .withdrawn: "withdrawn"
        case .unreadable: "unreadable"
        case .full: "full"
        case .failed(let status): "http-\(status)"
        }
    }

    public init(_ error: any Error) {
        if let known = error as? AssistantProblem { self = known; return }
        switch (error as? URLError)?.code {
        case .notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .dataNotAllowed, .internationalRoamingOff: self = .noInternet
        default: self = .cut
        }
    }
}

extension AssistantService {
    /// The same for both: open, look at the status, and give each message to `read`. `read` says when the end came.
    static func stream(_ request: @escaping @Sendable () async throws -> URLRequest, on wire: any AssistantWire, problem: @escaping @Sendable (Int, Data) -> AssistantProblem,
                       reader: @escaping @Sendable () -> any AssistantStreamReader) -> AsyncThrowingStream<AssistantEvent, any Error> {
        AsyncThrowingStream { output in
            let work = Task {
                do {
                    let reply = try await wire.open(try await request())
                    guard reply.status == 200 else { throw problem(reply.status, (try? await reply.all()) ?? Data()) }
                    var lines = EventLines(), reader = reader()
                    func take(_ messages: [String]) throws -> Bool {
                        for message in messages {
                            // A new kind of message is no error, and OpenAI can end with "[DONE]".
                            guard let value = try? JSONValue(parsing: message) else { continue }
                            for event in try reader.take(value) {
                                output.yield(event)
                                if case .ended = event { return true }
                            }
                        }
                        return false
                    }
                    for try await piece in reply.body where try take(lines.take(piece)) { return output.finish() }
                    guard try take(lines.end()) else { throw AssistantProblem.cut }
                    output.finish()
                } catch { output.finish(throwing: error is CancellationError ? error : AssistantProblem(error)) }
            }
            output.onTermination = { _ in work.cancel() }
        }
    }
}

protocol AssistantStreamReader {
    mutating func take(_ message: JSONValue) throws -> [AssistantEvent]
}
