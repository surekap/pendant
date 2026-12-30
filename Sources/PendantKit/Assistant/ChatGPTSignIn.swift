import Crypto
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Security)
import Security
#endif

/// One ChatGPT account on this iPhone. Only for the Keychain.
public struct ChatGPTAccount: Codable, Equatable, Sendable {
    public var clientID: String
    /// Who it is, for a later sign-in. Never shown and never in the log.
    public var subject: String
    public var idToken: String
    public var accessToken: String
    public var refreshToken: String
    public var expires: Date
}

/// "Sign in with ChatGPT" for open-source apps: https://developers.openai.com/siwc/token-sharing-open-source/sign-in
public struct ChatGPTSignIn: Sendable {
    public enum Problem: Error, Equatable { case refused, wrongAnswer, noPlanUse, otherAccount, signInAgain }

    static let issuer = "https://auth.openai.com", firstClientID = "dynamic_agent_client", resource = "https://api.openai.com/v1"
    static let planScope = "chatgpt.tokens.use.direct"
    static let path = "/auth/callback"

    /// One try. A new one has new secrets.
    public struct Attempt: Sendable {
        public let page: URL
        let clientID: String?, subject: String?, redirect: String, state: String, nonce: String, verifier: String
    }

    private let wire: any AssistantWire
    private let now: @Sendable () -> Date
    private let isSigned: @Sendable (_ token: String, _ keys: JSONValue) -> Bool

    public init(wire: any AssistantWire) { self.init(wire: wire, now: { .now }, isSigned: Self.isSigned) }
    init(wire: any AssistantWire, now: @escaping @Sendable () -> Date, isSigned: @escaping @Sendable (String, JSONValue) -> Bool) { (self.wire, self.now, self.isSigned) = (wire, now, isSigned) }

    /// `host`: the same UUID for this iPhone each time. `account`: the one that signs in again.
    public static func start(host: UUID, port: UInt16, account: ChatGPTAccount? = nil) -> Attempt {
        let redirect = "http://127.0.0.1:\(port)\(path)", state = secret(), nonce = secret(), verifier = secret()
        var items = [("client_id", account?.clientID ?? firstClientID), ("ext_agent_host_id", "urn:uuid:\(host.uuidString.lowercased())"), ("response_type", "code"), ("redirect_uri", redirect),
                     ("scope", "openid profile email offline_access resource.invoke \(planScope)"), ("resource", resource), ("state", state), ("nonce", nonce),
                     ("code_challenge_method", "S256"), ("code_challenge", base64URL(Data(SHA256.hash(data: Data(verifier.utf8)))))]
        items.append(account.map { ("id_token_hint", $0.idToken) } ?? ("agent_name_hint", "Chinwaggle"))
        return Attempt(page: URL(string: issuer + "/api/accounts/authorize?" + form(items))!, clientID: account?.clientID, subject: account?.subject, redirect: redirect, state: state, nonce: nonce, verifier: verifier)
    }

    /// `callback`: the path and the query that the browser asked the listener for. Nil: this is not the callback, so go on listening.
    public static func isCallback(_ callback: String, of attempt: Attempt) -> Bool {
        guard let parts = URLComponents(string: callback), parts.path == path else { return false }
        return parts.queryItems?.filter { $0.name == "state" }.map(\.value) == [attempt.state]
    }

    public func finish(_ attempt: Attempt, callback: String) async throws -> ChatGPTAccount {
        guard Self.isCallback(callback, of: attempt) else { throw Problem.wrongAnswer }
        // A plus is a space here, and `URLComponents` does not know that.
        let query = URLComponents(string: callback.replacingOccurrences(of: "+", with: "%20"))?.queryItems ?? []
        func value(_ name: String) -> String? { query.first { $0.name == name }?.value.flatMap { $0.isEmpty ? nil : $0 } }
        if value("error") != nil { throw Problem.refused }
        if let iss = value("iss"), iss != Self.issuer { throw Problem.wrongAnswer }
        let given = value("client_id")
        // A known account keeps its ID. A new one must get its own.
        guard let code = value("code"), let clientID = attempt.clientID ?? given, clientID != Self.firstClientID, given == nil || given == clientID else { throw Problem.wrongAnswer }
        let answer = try await ask("oauth/token", [("grant_type", "authorization_code"), ("client_id", clientID), ("code", code), ("code_verifier", attempt.verifier),
                                             ("redirect_uri", attempt.redirect), ("resource", Self.resource)])
        guard let idToken = answer["id_token"]?.string, let refresh = answer["refresh_token"]?.string else { throw Problem.wrongAnswer }
        let subject = try await checked(idToken, clientID: clientID, nonce: attempt.nonce)
        if let known = attempt.subject, known != subject { throw Problem.otherAccount }
        guard let scopes = answer["scope"]?.string, scopes.split(separator: " ").contains(Substring(Self.planScope)) else { throw Problem.noPlanUse }
        return try account(answer, .init(clientID: clientID, subject: subject, idToken: idToken, accessToken: "", refreshToken: refresh, expires: .distantPast))
    }

    /// The old refresh token is of no use afterwards: store the new account before anything else. One at a time: see `ChatGPTTokens`.
    func refreshed(_ old: ChatGPTAccount) async throws -> ChatGPTAccount {
        try account(try await ask("oauth/token", [("grant_type", "refresh_token"), ("client_id", old.clientID), ("refresh_token", old.refreshToken), ("resource", Self.resource)]), old)
    }

    /// At OpenAI. The caller removes the tokens here also when this fails.
    public func signOut(_ account: ChatGPTAccount) async throws {
        _ = try await ask("oauth/revoke", [("token", account.refreshToken), ("token_type_hint", "refresh_token"), ("client_id", account.clientID)])
    }

    private func account(_ answer: JSONValue, _ old: ChatGPTAccount) throws -> ChatGPTAccount {
        guard let token = answer["access_token"]?.string, !token.isEmpty else { throw Problem.wrongAnswer }
        var new = old
        (new.accessToken, new.expires) = (token, now().addingTimeInterval(TimeInterval(answer["expires_in"]?.int ?? 3_600)))
        if let refresh = answer["refresh_token"]?.string { new.refreshToken = refresh }
        return new
    }

    private func ask(_ place: String, _ values: [(String, String)]) async throws -> JSONValue {
        var http = URLRequest(url: URL(string: "\(Self.issuer)/api/accounts/\(place)")!, timeoutInterval: 30)
        http.httpMethod = "POST"
        http.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "content-type")
        http.httpBody = Data(Self.form(values).utf8)
        let reply = try await wire.open(http), data = try await reply.all(), answer = (try? JSONValue(parsing: data)) ?? .null
        guard reply.status == 200 else {
            let code = answer["error"]?.string ?? answer["error"]?["code"]?.string ?? ""
            if code == "invalid_grant" || code == "invalid_client" || code.hasPrefix("refresh_token_") { throw Problem.signInAgain }
            throw [429, 500, 502, 503, 504].contains(reply.status) ? AssistantProblem.busy : .failed(reply.status)
        }
        return answer
    }

    // MARK: The ID token

    private func checked(_ token: String, clientID: String, nonce: String) async throws -> String {
        let reply = try await wire.open(URLRequest(url: URL(string: Self.issuer + "/.well-known/jwks.json")!, timeoutInterval: 30))
        guard reply.status == 200 else { throw AssistantProblem.failed(reply.status) }
        let keys = try JSONValue(parsing: try await reply.all()), parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, isSigned(token, keys), let body = Self.data(base64URL: String(parts[1])), let claims = try? JSONValue(parsing: body) else { throw Problem.wrongAnswer }
        let audience = claims["aud"]?.string.map { [$0] } ?? claims["aud"]?.array?.compactMap(\.string) ?? []
        guard claims["iss"]?.string == Self.issuer, audience.contains(clientID), audience.count == 1 || claims["azp"]?.string == clientID, claims["nonce"]?.string == nonce,
              let expires = claims["exp"]?.int, Date(timeIntervalSince1970: TimeInterval(expires)) > now().addingTimeInterval(-60), let subject = claims["sub"]?.string, !subject.isEmpty else { throw Problem.wrongAnswer }
        return subject
    }

    static func isSigned(_ token: String, _ keys: JSONValue) -> Bool {
        #if canImport(Security)
        let parts = token.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3, let head = data(base64URL: parts[0]).flatMap({ try? JSONValue(parsing: $0) }), head["alg"]?.string == "RS256", let kid = head["kid"]?.string,
              let key = keys["keys"]?.array?.first(where: { $0["kid"]?.string == kid && $0["kty"]?.string == "RSA" }), let n = key["n"]?.string.flatMap(data(base64URL:)),
              let e = key["e"]?.string.flatMap(data(base64URL:)), n.count >= 256, !e.isEmpty, let signature = data(base64URL: parts[2]) else { return false }
        // Apple takes a public key as PKCS #1: a sequence of two numbers.
        let der = field(0x30, field(0x02, number(n)) + field(0x02, number(e)))
        guard let real = SecKeyCreateWithData(der as CFData, [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic] as CFDictionary, nil) else { return false }
        return SecKeyVerifySignature(real, .rsaSignatureMessagePKCS1v15SHA256, Data("\(parts[0]).\(parts[1])".utf8) as CFData, signature as CFData, nil)
        #else
        return false
        #endif
    }

    private static func number(_ data: Data) -> Data { data.first.map { $0 >= 0x80 } == true ? Data([0]) + data : data }

    private static func field(_ tag: UInt8, _ body: Data) -> Data {
        if body.count < 128 { return Data([tag, UInt8(body.count)]) + body }
        var length = body.count, bytes: [UInt8] = []
        while length > 0 { bytes.insert(UInt8(length & 0xff), at: 0); length >>= 8 }
        return Data([tag, 0x80 | UInt8(bytes.count)] + bytes) + body
    }

    // MARK: Text

    static func secret() -> String {
        var random = SystemRandomNumberGenerator()
        return base64URL(Data((0..<32).map { _ in UInt8.random(in: 0...255, using: &random) }))
    }

    static func base64URL(_ data: Data) -> String { data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "") }

    static func data(base64URL text: String) -> Data? {
        let plain = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        return Data(base64Encoded: plain + String(repeating: "=", count: (4 - plain.count % 4) % 4))
    }

    static func form(_ values: [(String, String)]) -> String {
        let plain = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return values.map { "\($0)=\($1.addingPercentEncoding(withAllowedCharacters: plain) ?? "")" }.joined(separator: "&")
    }
}

/// Gives a valid access token. Two requests at the same time share one refresh, because each refresh ends the token before it.
public actor ChatGPTTokens {
    private let signIn: ChatGPTSignIn
    private let load: @Sendable () throws -> ChatGPTAccount?
    private let save: @Sendable (ChatGPTAccount) throws -> Void
    private let now: @Sendable () -> Date
    private var refreshing: Task<ChatGPTAccount, any Error>?
    /// A new account that could not be stored. The stored one is of no use any more.
    private var unsaved: ChatGPTAccount?

    public init(signIn: ChatGPTSignIn, now: @escaping @Sendable () -> Date = { .now }, load: @escaping @Sendable () throws -> ChatGPTAccount?, save: @escaping @Sendable (ChatGPTAccount) throws -> Void) {
        (self.signIn, self.now, self.load, self.save) = (signIn, now, load, save)
    }

    public func token() async throws -> String {
        if let refreshing { return try await value(of: refreshing) }
        if let new = unsaved, (try? save(new)) != nil { unsaved = nil }
        guard let account = try unsaved ?? load() else { throw AssistantProblem.notSignedIn }
        if account.expires > now().addingTimeInterval(120) { return account.accessToken }
        // Not cancelled with the question: the answer has the only good refresh token.
        let work = Task { [signIn] in try await signIn.refreshed(account) }
        refreshing = work
        defer { refreshing = nil }
        let new = try await value(of: work, stores: true)
        return new
    }

    /// After a sign-in or a sign-out.
    public func forget() { unsaved = nil }

    private func value(of work: Task<ChatGPTAccount, any Error>, stores: Bool = false) async throws -> String {
        do {
            let new = try await work.value
            if stores {
                unsaved = new
                try save(new)
                unsaved = nil
            }
            return new.accessToken
        } catch ChatGPTSignIn.Problem.signInAgain { throw AssistantProblem.notSignedIn }
    }
}
