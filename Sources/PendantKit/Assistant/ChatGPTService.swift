import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// ChatGPT through the Responses API, with the plan of the person ("Sign in with ChatGPT").
///
/// https://developers.openai.com/siwc/token-sharing-open-source/preview-limitations says which fields this way does not take.
public struct ChatGPTService: AssistantService {
    public struct Model: Hashable, Codable, Sendable {
        public let id: String, name: String
        public init(id: String, name: String) { (self.id, self.name) = (id, name) }
    }

    private static let base = "https://api.openai.com/v1/"
    /// This way takes functions only in a group.
    private static let group = "chinwaggle"
    private let wire: any AssistantWire
    private let token: @Sendable () async throws -> String

    /// `token`: a valid access token, asked for at each request.
    public init(wire: any AssistantWire, token: @escaping @Sendable () async throws -> String) { (self.wire, self.token) = (wire, token) }

    public func answer(_ request: AssistantRequest) -> AsyncThrowingStream<AssistantEvent, any Error> {
        Self.stream({ [token] in try Self.http(request, token: try await token()) }, on: wire, problem: { Self.problem($0, $1) }) { Reader() }
    }

    public func prepare() async throws { _ = try await token() }

    /// The models of this account, in the order of OpenAI.
    public func models() async throws -> [Model] {
        var http = URLRequest(url: URL(string: Self.base + "models")!, timeoutInterval: 30)
        http.setValue("Bearer \(try await token())", forHTTPHeaderField: "authorization")
        let reply = try await wire.open(http), data = try await reply.all(limit: 5_000_000)
        guard reply.status == 200 else { throw Self.problem(reply.status, data) }
        return ((try? JSONValue(parsing: data))?["models"]?.array ?? []).compactMap { one in
            guard one["visibility"]?.string == "list", let id = one["slug"]?.string else { return nil }
            return Model(id: id, name: one["display_name"]?.string ?? id)
        }
    }

    static func http(_ request: AssistantRequest, token: String) throws -> URLRequest {
        var http = URLRequest(url: URL(string: base + "responses")!, timeoutInterval: 90)
        http.httpMethod = "POST"
        http.setValue("application/json", forHTTPHeaderField: "content-type")
        http.setValue("Bearer \(token)", forHTTPHeaderField: "authorization")
        http.httpBody = try body(request).encoded()
        return http
    }

    static func body(_ request: AssistantRequest) -> JSONValue {
        var tools: [JSONValue] = []
        if !request.tools.isEmpty {
            tools.append(["type": "namespace", "name": .string(group), "description": "Tools on the person's iPhone.", "tools": .array(request.tools.map {
                ["type": "function", "name": .string($0.name), "description": .string($0.description), "parameters": $0.schema, "strict": false]
            })])
        }
        if request.searchesWeb { tools.append(["type": "web_search"]) }
        var body: JSONValue = ["model": .string(request.model), "instructions": .string(request.instructions), "input": .array(request.items.flatMap(input)),
                               "reasoning": ["effort": "low"], "include": ["reasoning.encrypted_content"], "store": false, "stream": true]
        if !tools.isEmpty { body.set("tools", .array(tools)) }
        return body
    }

    private static func input(_ item: AssistantItem) -> [JSONValue] {
        switch item {
        case .question(let text, let pictures):
            [["type": "message", "role": "user", "content": .array([["type": "input_text", "text": .string(text)]]
                + pictures.map { ["type": "input_image", "image_url": .string("data:image/jpeg;base64," + $0.base64EncodedString())] })]]
        // OpenAI stores nothing, so it knows its reasoning only from the encrypted text.
        case .replay(let items): items.filter { $0["type"]?.string != "reasoning" || $0["encrypted_content"]?.string != nil }
        case .results(let results): results.map { ["type": "function_call_output", "call_id": .string($0.callID), "output": .string($0.text)] }
        }
    }

    static func problem(_ status: Int, _ body: Data) -> AssistantProblem {
        problem((try? JSONValue(parsing: body))?["error"]?["code"]?.string, status)
    }

    private static func problem(_ code: String?, _ status: Int) -> AssistantProblem {
        switch (code, status) {
        case ("subscription_sharing_usage_limit_exceeded", _): .limitReached
        case ("context_length_exceeded", _): .full
        case ("subscription_sharing_invalid_user", _), (_, 401): .notSignedIn
        case ("subscription_sharing_usage_unavailable", _), ("subscription_sharing_user_unavailable", _), ("rate_limit_exceeded", _), ("server_error", _), (_, 429), (_, 503): .busy
        case (_, 403): .notPermitted
        default: .failed(status)
        }
    }

    struct Reader: AssistantStreamReader {
        private var items: [JSONValue] = []

        mutating func take(_ message: JSONValue) throws -> [AssistantEvent] {
            switch message["type"]?.string {
            case "response.output_text.delta", "response.refusal.delta":
                if let text = message["delta"]?.string, !text.isEmpty { return [.text(text)] }
            case "response.output_item.done":
                guard let item = message["item"] else { break }
                items.append(item)
                if item["type"]?.string == "web_search_call", let query = item["action"]?["query"]?.string { return [.webSearch(query)] }
            case "response.completed":
                let calls = items.compactMap { item -> AssistantCall? in
                    guard item["type"]?.string == "function_call", let id = item["call_id"]?.string, let name = item["name"]?.string else { return nil }
                    let json = item["arguments"]?.string ?? ""
                    return AssistantCall(id: id, name: name, arguments: json.isEmpty ? .object([:]) : try? JSONValue(parsing: json))
                }
                let isRefused = items.contains { $0["content"]?.array?.contains { $0["type"]?.string == "refusal" } == true }
                return [.ended(!calls.isEmpty ? .tools : isRefused ? .refused : .answer, calls: calls, replay: items)]
            case "response.incomplete":
                let isFiltered = message["response"]?["incomplete_details"]?["reason"]?.string == "content_filter"
                return [.ended(isFiltered ? .refused : .tooLong, calls: [], replay: items)]
            case "response.failed": throw ChatGPTService.problem(message["response"]?["error"]?["code"]?.string, 500)
            case "error": throw ChatGPTService.problem(message["code"]?.string ?? message["error"]?["code"]?.string, 500)
            default: break
            }
            return []
        }
    }
}
