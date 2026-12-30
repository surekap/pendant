import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Claude through the Messages API, with the person's own API key.
///
/// https://platform.claude.com/docs/en/build-with-claude/streaming
public struct ClaudeService: AssistantService {
    public struct Model: Hashable, Sendable { public let id: String, name: String }
    /// The first one is used until the person chooses.
    public static let models = [Model(id: "claude-opus-5-6", name: "Claude Opus 5.6"), Model(id: "claude-sonnet-5-6", name: "Claude Sonnet 5.6"),
                                Model(id: "claude-haiku-5-5", name: "Claude Haiku 5.5")]

    private let wire: any AssistantWire
    private let key: @Sendable () async throws -> String

    /// `key`: asked for at each request, so that it is not kept here.
    public init(wire: any AssistantWire, key: @escaping @Sendable () async throws -> String) { (self.wire, self.key) = (wire, key) }

    public func answer(_ request: AssistantRequest) -> AsyncThrowingStream<AssistantEvent, any Error> {
        Self.stream({ [key] in try Self.http(request, key: try await key()) }, on: wire, problem: Self.problem) { Reader() }
    }

    static func http(_ request: AssistantRequest, key: String) throws -> URLRequest {
        var http = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!, timeoutInterval: 90)
        http.httpMethod = "POST"
        http.setValue("application/json", forHTTPHeaderField: "content-type")
        http.setValue(key, forHTTPHeaderField: "x-api-key")
        http.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
        // When a safety check stops the model, Anthropic lets another one answer in the same request. Haiku does not have this.
        if hasFallback(request.model) { http.setValue("server-side-fallback-2026-07-01", forHTTPHeaderField: "anthropic-beta") }
        http.httpBody = try body(request).encoded()
        return http
    }

    private static func hasFallback(_ model: String) -> Bool { !model.contains("haiku") }

    static func body(_ request: AssistantRequest) -> JSONValue {
        var tools: [JSONValue] = request.tools.map { ["name": .string($0.name), "description": .string($0.description), "input_schema": $0.schema, "eager_input_streaming": true] }
        // The simple search: the newer ones also run code, and that takes time.
        if request.searchesWeb { tools.append(["type": "web_search_20250305", "name": "web_search", "max_uses": 3]) }
        var body: JSONValue = [
            "model": .string(request.model), "max_tokens": 16_000, "stream": true, "system": .string(request.instructions),
            "output_config": ["effort": "low"], "cache_control": ["type": "ephemeral"], "messages": .array(messages(request.items))
        ]
        if !tools.isEmpty { body.set("tools", .array(tools)) }
        if hasFallback(request.model) { body.set("fallbacks", "default") }
        return body
    }

    private static func messages(_ items: [AssistantItem]) -> [JSONValue] {
        var messages: [(role: String, content: [JSONValue])] = []
        for item in items {
            let (role, content): (String, [JSONValue]) = switch item {
            case .question(let text, let pictures):
                ("user", pictures.map { ["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": .string($0.base64EncodedString())]] } + [["type": "text", "text": .string(text)]])
            case .replay(let blocks): ("assistant", blocks)
            case .results(let results):
                ("user", results.map { ["type": "tool_result", "tool_use_id": .string($0.callID), "content": .string($0.text), "is_error": .bool($0.isError)] })
            }
            // Two steps of one side are one message, for example after a pause of the service.
            if messages.last?.role == role { messages[messages.count - 1].content += content } else { messages.append((role, content)) }
        }
        return messages.filter { !$0.content.isEmpty }.map { ["role": .string($0.role), "content": .array($0.content)] }
    }

    static func problem(_ status: Int, _ body: Data) -> AssistantProblem {
        let error = (try? JSONValue(parsing: body))?["error"]
        // "Your credit balance is too low" comes as a 400.
        if status == 402 || error?["message"]?.string?.lowercased().contains("credit balance") == true { return .limitReached }
        if status == 413 || error?["message"]?.string?.lowercased().contains("prompt is too long") == true { return .full }
        return problem(error?["type"]?.string, status)
    }

    private static func problem(_ type: String?, _ status: Int) -> AssistantProblem {
        switch (type, status) {
        case ("authentication_error", _), (_, 401): .notSignedIn
        case ("permission_error", _), (_, 403): .notPermitted
        case ("billing_error", _): .limitReached
        case ("rate_limit_error", _), ("overloaded_error", _), (_, 429), (_, 529), (_, 503): .busy
        default: .failed(status)
        }
    }

    struct Reader: AssistantStreamReader {
        private var blocks: [Int: JSONValue] = [:], inputs: [Int: String] = [:]
        private var reason: String?

        mutating func take(_ message: JSONValue) throws -> [AssistantEvent] {
            let index = message["index"]?.int ?? 0
            switch message["type"]?.string {
            case "content_block_start":
                blocks[index] = message["content_block"]
                if let text = message["content_block"]?["text"]?.string, !text.isEmpty { return [.text(text)] }
            case "content_block_delta": return take(message["delta"] ?? .null, index)
            case "content_block_stop":
                guard let json = inputs.removeValue(forKey: index) else { break }
                let input = json.isEmpty ? .object([:]) : try? JSONValue(parsing: json)
                blocks[index]?.set("input", input)
                if input == nil { broken.insert(index) }
                if blocks[index]?["type"]?.string == "server_tool_use", let query = input?["query"]?.string { return [.webSearch(query)] }
            case "message_delta": reason = message["delta"]?["stop_reason"]?.string ?? reason
            case "message_stop": return [end()]
            case "error": throw ClaudeService.problem(message["error"]?["type"]?.string, 500)
            default: break
            }
            return []
        }

        private var broken: Set<Int> = []

        private mutating func take(_ delta: JSONValue, _ index: Int) -> [AssistantEvent] {
            switch delta["type"]?.string {
            case "text_delta":
                let text = delta["text"]?.string ?? ""
                blocks[index]?.append(text, to: "text")
                return text.isEmpty ? [] : [.text(text)]
            case "input_json_delta": inputs[index, default: ""] += delta["partial_json"]?.string ?? ""
            case "thinking_delta": blocks[index]?.append(delta["thinking"]?.string ?? "", to: "thinking")
            case "signature_delta": blocks[index]?.set("signature", delta["signature"])
            case "citations_delta":
                if let citation = delta["citation"] {
                    let old = blocks[index]?["citations"]?.array ?? []
                    blocks[index]?.set("citations", .array(old + [citation]))
                }
            default: break
            }
            return []
        }

        private func end() -> AssistantEvent {
            let all = blocks.sorted { $0.key < $1.key }
            let end: AssistantEnd = switch reason {
            case "tool_use": .tools
            case "pause_turn": .goesOn
            case "refusal": .refused
            case "max_tokens", "model_context_window_exceeded": .tooLong
            default: .answer
            }
            let calls = end != .tools ? [] : all.compactMap { index, block -> AssistantCall? in
                guard block["type"]?.string == "tool_use", let id = block["id"]?.string, let name = block["name"]?.string else { return nil }
                return AssistantCall(id: id, name: name, arguments: broken.contains(index) ? nil : block["input"])
            }
            // The service does not take an empty text back. A call that could not be read gets an empty input.
            let replay = all.compactMap { index, block -> JSONValue? in
                if block["type"]?.string == "text", block["text"]?.string?.isEmpty != false { return nil }
                guard broken.contains(index) else { return block }
                var block = block
                block.set("input", .object([:]))
                return block
            }
            return .ended(end, calls: calls, replay: replay)
        }
    }
}
