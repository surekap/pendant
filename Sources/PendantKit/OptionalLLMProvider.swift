import Domain
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum OptionalLLMProviderError: Error, Equatable, Sendable {
    case invalidEndpoint
    case prohibitedEndpoint
    case transcriptTooLarge
    case transportFailed
    case httpFailure(Int)
    case malformedResponse
}

public protocol OptionalLLMTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

private final class NoRedirectSessionDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

public struct URLSessionOptionalLLMTransport: OptionalLLMTransport {
    private static let session = URLSession(configuration: .ephemeral, delegate: NoRedirectSessionDelegate(), delegateQueue: nil)
    public init() {}
    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await Self.session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw OptionalLLMProviderError.transportFailed }
        return (data, http)
    }
}

/// Explicit opt-in OpenAI-compatible text provider. It never accepts audio,
/// never configures a Limitless host, and permits HTTP only on loopback hosts.
public struct OptionalLLMProvider: Sendable {
    public static let maximumTranscriptBytes = 2 * 1_024 * 1_024
    private var beforeSend: SendCheck = {}

    public func checking(_ check: @escaping SendCheck) -> Self {
        var copy = self
        copy.beforeSend = {
            try await beforeSend()
            try await check()
        }
        return copy
    }

    private let transport: any OptionalLLMTransport

    public init(transport: any OptionalLLMTransport = URLSessionOptionalLLMTransport()) {
        self.transport = transport
    }

    public func generate(
        _ request: LLMGenerationRequest,
        configuration: OptionalLLMConfiguration,
        jsonMode: Bool = false
    ) async throws -> LLMGenerationResult {
        let endpoint = try validate(configuration)
        guard request.transcript.lengthOfBytes(using: .utf8) <= Self.maximumTranscriptBytes else {
            throw OptionalLLMProviderError.transcriptTooLarge
        }
        do {
            return try await perform(request, endpoint: endpoint, configuration: configuration, jsonMode: jsonMode)
        } catch OptionalLLMProviderError.httpFailure(let status) where jsonMode && [400, 404, 422, 501].contains(status) {
            // ponytail: response_format support varies across OpenAI-compatible
            // servers; retry once without it rather than failing the summary.
            return try await perform(request, endpoint: endpoint, configuration: configuration, jsonMode: false)
        }
    }

    private func perform(
        _ request: LLMGenerationRequest,
        endpoint: URL,
        configuration: OptionalLLMConfiguration,
        jsonMode: Bool
    ) async throws -> LLMGenerationResult {
        let body = ChatRequest(
            model: configuration.model,
            messages: [
                Message(role: "system", content: request.instruction),
                Message(role: "user", content: request.transcript)
            ],
            responseFormat: jsonMode ? ChatRequest.ResponseFormat(type: "json_object") : nil,
            // A model on this Mac that thinks first (Qwen3.5) takes minutes over a summary it does not need to think about.
            // Only sent to a local server: other endpoints may reject a field they do not know.
            reasoningEffort: Self.isLoopback(endpoint.host?.lowercased() ?? "") ? "none" : nil
        )
        var urlRequest = URLRequest(url: endpoint)
        urlRequest.httpMethod = "POST"
        urlRequest.timeoutInterval = 600 // a local model may need minutes to load and to think; the default is 60 s
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let key = configuration.apiKey, !key.isEmpty {
            urlRequest.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        urlRequest.httpBody = try JSONEncoder().encode(body)

        let (data, response): (Data, HTTPURLResponse)
        try await beforeSend()
        do { (data, response) = try await transport.send(urlRequest) }
        catch { throw OptionalLLMProviderError.transportFailed }
        guard (200..<300).contains(response.statusCode) else {
            throw OptionalLLMProviderError.httpFailure(response.statusCode)
        }
        guard let content = try? JSONDecoder().decode(ChatResponse.self, from: data).choices.first?.message.content,
              !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw OptionalLLMProviderError.malformedResponse
        }
        let host = endpoint.host?.lowercased() ?? ""
        return LLMGenerationResult(
            text: content,
            providerHost: host,
            model: configuration.model,
            processedRemotely: !Self.isLoopback(host)
        )
    }

    private func validate(_ configuration: OptionalLLMConfiguration) throws -> URL {
        let url = configuration.endpoint
        guard !configuration.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw OptionalLLMProviderError.invalidEndpoint
        }
        switch EndpointPolicy.check(url) {
        case .allowed: return url
        case .invalid: throw OptionalLLMProviderError.invalidEndpoint
        case .prohibited: throw OptionalLLMProviderError.prohibitedEndpoint
        }
    }

    public static func isLoopback(_ host: String) -> Bool { EndpointPolicy.isLoopback(host) }
}

private struct ChatRequest: Codable {
    let model: String
    let messages: [Message]
    var responseFormat: ResponseFormat?
    var reasoningEffort: String?

    struct ResponseFormat: Codable { let type: String }
    enum CodingKeys: String, CodingKey { case model, messages, responseFormat = "response_format", reasoningEffort = "reasoning_effort" }
}

private struct Message: Codable {
    let role: String
    let content: String
}

private struct ChatResponse: Codable {
    struct Choice: Codable { let message: Message }
    let choices: [Choice]
}
