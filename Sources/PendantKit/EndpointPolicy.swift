import Domain
import Foundation

/// Where audio or text may be sent: HTTPS anywhere except Limitless hosts, plain HTTP only on this Mac.
public enum EndpointPolicy {
    public enum Verdict: Equatable, Sendable { case allowed, invalid, prohibited }

    public static func check(_ url: URL) -> Verdict {
        guard let host = url.host?.lowercased(), !host.isEmpty else { return .invalid }
        guard !host.contains("limitless") else { return .prohibited }
        switch url.scheme?.lowercased() {
        case "https": return .allowed
        case "http": return isLoopback(host) ? .allowed : .invalid
        default: return .invalid
        }
    }

    public static func isLoopback(_ host: String) -> Bool {
        host == "localhost" || host == "127.0.0.1" || host == "::1"
    }
}

/// A draft is never consulted by a running job. Changing origin discards the old
/// credential immediately, including while the user is partway through typing.
public struct ProviderDraft: Sendable {
    public var endpoint: String {
        didSet {
            if account == nil || account != Self.account(for: oldValue) { key = "" }
        }
    }
    public var model: String
    public var key: String

    public init(endpoint: String, model: String, key: String = "") {
        self.endpoint = endpoint
        self.model = model
        self.key = key
    }

    public static func account(for address: String) -> String? {
        guard let url = URL(string: address), EndpointPolicy.check(url) == .allowed,
              url.user == nil, url.password == nil, url.fragment == nil,
              let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased() else { return nil }
        let port = url.port ?? (scheme == "https" ? 443 : 80)
        guard (1...65535).contains(port) else { return nil }
        return "optional-llm-api-key:\(scheme)://\(host):\(port)"
    }

    public var account: String? { Self.account(for: endpoint) }

    public var configuration: OptionalLLMConfiguration? {
        guard account != nil, let url = URL(string: endpoint),
              !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return OptionalLLMConfiguration(endpoint: url, model: model, apiKey: key.isEmpty ? nil : key)
    }
}
