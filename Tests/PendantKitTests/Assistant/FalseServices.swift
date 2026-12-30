import Foundation
import Synchronization
import XCTest
@testable import PendantKit
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Answers each request with the next text, cut into pieces of `size` bytes.
final class FalseWire: AssistantWire {
    struct Answer { var status = 200; var text: String; var size = 7; var error: AssistantProblem?; var headers: [String: String] = [:] }
    private let state: Mutex<(answers: [Answer], requests: [URLRequest])>
    var requests: [URLRequest] { state.withLock { $0.requests } }

    init(_ answers: [Answer]) { state = Mutex((answers, [])) }

    func open(_ request: URLRequest) async throws -> AssistantReply {
        let answer = try state.withLock { state in
            state.requests.append(request)
            guard !state.answers.isEmpty else { throw AssistantProblem.noInternet }
            return state.answers.removeFirst()
        }
        return AssistantReply(status: answer.status, headers: answer.headers, body: AsyncThrowingStream { output in
            let data = Data(answer.text.utf8)
            for start in stride(from: 0, to: data.count, by: answer.size) { output.yield(data.subdata(in: start..<min(start + answer.size, data.count))) }
            output.finish(throwing: answer.error)
        })
    }

    func body(_ place: Int) throws -> JSONValue { try JSONValue(parsing: try XCTUnwrap(requests[place].httpBody)) }
}

/// Plays one list of events for each request.
final class FalseService: AssistantService {
    private let state: Mutex<(rounds: [[AssistantEvent]], requests: [AssistantRequest])>
    var requests: [AssistantRequest] { state.withLock { $0.requests } }
    init(_ rounds: [[AssistantEvent]]) { state = Mutex((rounds, [])) }

    func answer(_ request: AssistantRequest) -> AsyncThrowingStream<AssistantEvent, any Error> {
        let events = state.withLock { state in
            state.requests.append(request)
            return state.rounds.isEmpty ? [] : state.rounds.removeFirst()
        }
        return AsyncThrowingStream { output in
            events.forEach { output.yield($0) }
            output.finish()
        }
    }
}

func sse(_ messages: String...) -> String { messages.map { "event: x\ndata: \($0)\n\n" }.joined() }

func all<Element>(_ stream: AsyncThrowingStream<Element, any Error>) async -> ([Element], AssistantProblem?) {
    var found: [Element] = []
    do { for try await one in stream { found.append(one) } } catch { return (found, error as? AssistantProblem ?? .failed(-1)) }
    return (found, nil)
}
