import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// One request whose answer comes in pieces. The tests give their own.
public protocol AssistantWire: Sendable {
    func open(_ request: URLRequest) async throws -> AssistantReply
}

public struct AssistantReply: Sendable {
    public var status: Int
    public var headers: [String: String]
    public var body: AsyncThrowingStream<Data, any Error>

    /// `headers`: the names in small letters.
    public init(status: Int, headers: [String: String] = [:], body: AsyncThrowingStream<Data, any Error>) { (self.status, self.headers, self.body) = (status, headers, body) }

    /// For a short answer, such as an error.
    public func all(limit: Int = 1_000_000) async throws -> Data {
        var data = Data()
        for try await piece in body {
            data += piece
            guard data.count <= limit else { throw AssistantProblem.unreadable }
        }
        return data
    }
}

/// The messages of a stream of "server-sent events". The pieces can be cut at any byte.
struct EventLines {
    private var line = Data(), data: [String] = []

    mutating func take(_ piece: Data) -> [String] {
        var messages: [String] = []
        for byte in piece {
            if byte != UInt8(ascii: "\n") { line.append(byte); continue }
            if line.last == UInt8(ascii: "\r") { line.removeLast() }
            let text = String(decoding: line, as: UTF8.self)
            line.removeAll(keepingCapacity: true)
            if text.isEmpty {
                if !data.isEmpty { messages.append(data.joined(separator: "\n")) }
                data = []
            } else if text.hasPrefix("data:") {
                let rest = text.dropFirst(5)
                data.append(String(rest.first == " " ? rest.dropFirst() : rest))
            }
        }
        return messages
    }

    /// A stream can end without the last empty line.
    mutating func end() -> [String] { take(Data("\n\n".utf8)) }
}

#if canImport(Darwin)
/// The real network. Nothing is kept on the disk, and a redirect is not followed: it could carry a key to another host.
public final class AssistantNetwork: NSObject, AssistantWire, URLSessionTaskDelegate, Sendable {
    private let session: URLSession

    public override init() {
        let settings = URLSessionConfiguration.ephemeral
        settings.waitsForConnectivity = false
        settings.urlCache = nil
        settings.httpCookieStorage = nil
        session = URLSession(configuration: settings)
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? { nil }

    public func open(_ request: URLRequest) async throws -> AssistantReply {
        guard let url = request.url, url.scheme == "https", EndpointPolicyForAssistant.allows(url) else { throw AssistantProblem.unreadable }
        let bytes: URLSession.AsyncBytes, response: URLResponse
        do { (bytes, response) = try await session.bytes(for: request, delegate: self) } catch { throw AssistantProblem(error) }
        guard let answer = response as? HTTPURLResponse else { throw AssistantProblem.unreadable }
        let headers = Dictionary(answer.allHeaderFields.compactMap { key, value in (key as? String).map { ($0.lowercased(), "\(value)") } }) { $1 }
        let body = AsyncThrowingStream<Data, any Error> { output in
            let work = Task {
                do {
                    var piece = Data()
                    for try await byte in bytes {
                        piece.append(byte)
                        if byte == UInt8(ascii: "\n") || piece.count >= 16_384 { output.yield(piece); piece = Data() }
                    }
                    if !piece.isEmpty { output.yield(piece) }
                    output.finish()
                } catch { output.finish(throwing: AssistantProblem(error)) }
            }
            output.onTermination = { _ in work.cancel() }
        }
        return AssistantReply(status: answer.statusCode, headers: headers, body: body)
    }
}
#endif

/// The app never calls Limitless.
enum EndpointPolicyForAssistant {
    static func allows(_ url: URL) -> Bool { url.host.map { !$0.isEmpty && !$0.lowercased().contains("limitless") } ?? false }
}
