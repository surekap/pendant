import Crypto
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The sign-in at one remote server. Only for the Keychain. Its tokens go to this server and to nobody else.
public struct MCPAccount: Codable, Equatable, Sendable {
    /// The address that the token is for.
    public var resource: String
    public var issuer: String
    var tokens: URL
    var clientID: String
    var clientSecret: String?
    /// How the client says who it is: "none", "client_secret_post" or "client_secret_basic".
    var method: String
    public var accessToken: String
    var refreshToken: String?
    public var expires: Date?
    var scopes: [String]
}

/// The sign-in of MCP: OAuth 2.1 with PKCE, for a client without a secret.
/// https://modelcontextprotocol.io/specification/2026-07-28/basic/authorization
public struct MCPSignIn: Sendable {
    public enum Problem: String, Error, Sendable {
        /// The server says nothing about a sign-in, or it takes no new apps. A token by hand can still work.
        case needsToken
        /// It does not follow a rule that keeps the sign-in safe.
        case notSafe
        case refused, wrongAnswer, signInAgain
    }

    static let path = "/callback"

    /// One try. A new one has new secrets.
    public struct Attempt: Sendable {
        public let page: URL
        let server: AuthorizationServer, client: Client, resource: String, redirect: String, state: String, verifier: String, scopes: [String]
    }

    struct AuthorizationServer: Equatable, Sendable {
        var issuer: String, authorize: URL, tokens: URL, register: URL?, scopes: [String], saysIssuer: Bool
    }

    struct Client: Equatable, Sendable { var id: String, secret: String?, method: String }

    private let wire: any AssistantWire
    private let now: @Sendable () -> Date

    public init(wire: any AssistantWire, now: @escaping @Sendable () -> Date = { .now }) { (self.wire, self.now) = (wire, now) }

    // MARK: The page

    /// `challenge`: the header of the server that asked for the sign-in. `old`: what the person permitted before stays permitted.
    public func start(_ address: URL, challenge: String?, port: UInt16, old: MCPAccount? = nil) async throws -> Attempt {
        let said = Self.parameters(challenge ?? "")
        let (resource, issuer, supported) = try await resource(of: address, at: said["resource_metadata"])
        let server = try await authorizationServer(issuer, for: address)
        let redirect = "http://127.0.0.1:\(port)\(Self.path)", client = try await register(at: server, redirect)
        var scopes = said["scope"].map { $0.split(separator: " ").map(String.init) } ?? supported
        if let old, old.issuer == server.issuer, old.resource == resource { scopes += old.scopes }
        if !scopes.isEmpty, server.scopes.contains("offline_access") { scopes.append("offline_access") }
        scopes = scopes.reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
        let state = ChatGPTSignIn.secret(), verifier = ChatGPTSignIn.secret()
        var items = [("response_type", "code"), ("client_id", client.id), ("redirect_uri", redirect), ("state", state), ("resource", resource),
                     ("code_challenge_method", "S256"), ("code_challenge", ChatGPTSignIn.base64URL(Data(SHA256.hash(data: Data(verifier.utf8)))))]
        if !scopes.isEmpty { items.append(("scope", scopes.joined(separator: " "))) }
        guard var parts = URLComponents(url: server.authorize, resolvingAgainstBaseURL: false) else { throw Problem.wrongAnswer }
        parts.percentEncodedQuery = [parts.percentEncodedQuery, ChatGPTSignIn.form(items)].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "&")
        guard let page = parts.url else { throw Problem.wrongAnswer }
        return Attempt(page: page, server: server, client: client, resource: resource, redirect: redirect, state: state, verifier: verifier, scopes: scopes)
    }

    /// The names and values after "Bearer".
    static func parameters(_ header: String) -> [String: String] {
        var all: [String: String] = [:]
        for match in header.matches(of: #/([A-Za-z_]+)\s*=\s*(?:"([^"]*)"|([^\s,"]+))/#) { all[String(match.1).lowercased()] = String(match.2 ?? match.3 ?? "") }
        return all
    }

    /// Who gives the tokens. The server may only speak for itself: with the address of another one, it would get a token of that one.
    private func resource(of address: URL, at said: String?) async throws -> (String, issuer: String, scopes: [String]) {
        var places = [Self.wellKnown("oauth-protected-resource", address), Self.wellKnown("oauth-protected-resource", Self.origin(address))]
        if let said {
            // Only of the server itself: else it could send this iPhone to each address in the person's own network.
            guard let url = URL(string: said), url.scheme == "https", Self.isSame(url, address) else { throw Problem.notSafe }
            places = [url]
        }
        for place in places.compactMap({ $0 }) {
            guard let facts = try await get(place) else { continue }
            guard let resource = facts["resource"]?.string, let its = URL(string: resource), Self.covers(its, address) else { throw Problem.notSafe }
            guard let issuer = facts["authorization_servers"]?.array?.first?.string else { throw Problem.needsToken }
            return (resource, issuer, facts["scopes_supported"]?.array?.compactMap(\.string) ?? [])
        }
        // Servers before 2025-06-18 gave the tokens themselves.
        guard let own = Self.origin(address) else { throw Problem.needsToken }
        return (address.absoluteString, own.absoluteString, [])
    }

    static func origin(_ url: URL) -> URL? {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        (parts.path, parts.query, parts.fragment, parts.user, parts.password) = ("", nil, nil, nil, nil)
        return parts.url
    }

    private static func isSame(_ one: URL, _ other: URL) -> Bool { one.host?.lowercased() == other.host?.lowercased() && (one.port ?? 443) == (other.port ?? 443) }

    /// A name in the internet, or the server that the person typed. An address in the person's own network is neither.
    static func isOpen(_ url: URL, for address: URL) -> Bool {
        guard url.scheme == "https", url.user == nil, let host = url.host?.lowercased() else { return false }
        if host == address.host?.lowercased() { return true }
        let labels = host.split(separator: ".", omittingEmptySubsequences: true)
        guard labels.count > 1, let last = labels.last, last.allSatisfy(\.isLetter) || last.hasPrefix("xn--") else { return false } // also no numbers
        return !["local", "localhost", "internal", "intranet", "lan", "home", "corp", "private", "arpa", "test"].contains(last) && !host.hasSuffix(".ts.net") && !host.hasSuffix(".ts.net.")
    }

    /// The same host, and the same path or one above it. RFC 9728 wants exactly the same address, but many real servers name
    /// the root of their host. The risk that stays: on a host with servers of several owners, one of them could get a token
    /// for the whole host. The person chose the server, and permits it on the page of the host.
    static func covers(_ resource: URL, _ address: URL) -> Bool {
        func pieces(_ url: URL) -> [String] { url.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init) }
        return resource.scheme == "https" && isSame(resource, address)
            && resource.user == nil && pieces(address).starts(with: pieces(resource))
    }

    private static func wellKnown(_ name: String, _ url: URL?) -> URL? {
        guard let url, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let path = parts.percentEncodedPath
        (parts.query, parts.fragment) = (nil, nil)
        parts.percentEncodedPath = "/.well-known/\(name)" + (path == "/" ? "" : path.hasSuffix("/") ? String(path.dropLast()) : path)
        return parts.url
    }

    private func authorizationServer(_ issuer: String, for own: URL) async throws -> AuthorizationServer {
        guard let url = URL(string: issuer), Self.isOpen(url, for: own), url.query == nil, url.fragment == nil else { throw Problem.notSafe }
        let base = issuer.hasSuffix("/") ? String(issuer.dropLast()) : issuer
        var places = [Self.wellKnown("oauth-authorization-server", url), Self.wellKnown("openid-configuration", url)]
        if !url.path.isEmpty, url.path != "/" { places.append(URL(string: base + "/.well-known/openid-configuration")) }
        for place in places.compactMap({ $0 }) {
            guard let facts = try await get(place) else { continue }
            // The document of another one is worth nothing.
            guard facts["issuer"]?.string == issuer else { throw Problem.notSafe }
            func address(_ name: String) throws -> URL? {
                guard let text = facts[name]?.string else { return nil }
                guard let url = URL(string: text), Self.isOpen(url, for: own) else { throw Problem.notSafe }
                return url
            }
            guard facts["code_challenge_methods_supported"]?.array?.contains("S256") == true else { throw Problem.notSafe }
            guard let authorize = try address("authorization_endpoint"), let tokens = try address("token_endpoint") else { throw Problem.wrongAnswer }
            return AuthorizationServer(issuer: issuer, authorize: authorize, tokens: tokens, register: try address("registration_endpoint"),
                                       scopes: facts["scopes_supported"]?.array?.compactMap(\.string) ?? [], saysIssuer: facts["authorization_response_iss_parameter_supported"]?.bool == true)
        }
        throw Problem.needsToken
    }

    /// Each sign-in has its own port, and many servers want exactly the address that they know. So each one registers again.
    private func register(at server: AuthorizationServer, _ redirect: String) async throws -> Client {
        guard let place = server.register else { throw Problem.needsToken }
        var http = URLRequest(url: place, timeoutInterval: 30)
        http.httpMethod = "POST"
        http.setValue("application/json", forHTTPHeaderField: "content-type")
        http.setValue("application/json", forHTTPHeaderField: "accept")
        http.httpBody = try (["client_name": "Chinwaggle", "redirect_uris": [.string(redirect)], "grant_types": ["authorization_code", "refresh_token"], "response_types": ["code"],
                              "token_endpoint_auth_method": "none", "application_type": "native"] as JSONValue).encoded()
        let reply = try await wire.open(http)
        if [429, 500, 502, 503, 504].contains(reply.status) { throw AssistantProblem.busy }
        guard [200, 201].contains(reply.status), let answer = try? JSONValue(parsing: await reply.all()), let id = answer["client_id"]?.string, !id.isEmpty else { throw Problem.needsToken }
        let secret = answer["client_secret"]?.string
        let method = answer["token_endpoint_auth_method"]?.string ?? (secret == nil ? "none" : "client_secret_basic")
        guard ["none", "client_secret_post", "client_secret_basic"].contains(method), method == "none" || secret != nil else { throw Problem.needsToken }
        return Client(id: id, secret: method == "none" ? nil : secret, method: method)
    }

    /// Nil when nothing is there.
    private func get(_ place: URL) async throws -> JSONValue? {
        var http = URLRequest(url: place, timeoutInterval: 20)
        http.setValue("application/json", forHTTPHeaderField: "accept")
        http.setValue(MCPClient.newest, forHTTPHeaderField: "mcp-protocol-version")
        let reply = try await wire.open(http)
        if [429, 500, 502, 503, 504].contains(reply.status) { throw AssistantProblem.busy }
        guard reply.status == 200, let value = try? JSONValue(parsing: await reply.all()), value.object != nil else { return nil }
        return value
    }

    // MARK: The answer of the page

    /// `callback`: the path and the query that the browser asked the listener for.
    public static func isCallback(_ callback: String, of attempt: Attempt) -> Bool {
        guard let parts = URLComponents(string: callback), parts.path == path else { return false }
        return parts.queryItems?.filter { $0.name == "state" }.map(\.value) == [attempt.state]
    }

    public func finish(_ attempt: Attempt, callback: String) async throws -> MCPAccount {
        guard Self.isCallback(callback, of: attempt) else { throw Problem.wrongAnswer }
        let query = URLComponents(string: callback.replacingOccurrences(of: "+", with: "%20"))?.queryItems ?? []
        func value(_ name: String) -> String? { query.first { $0.name == name }?.value.flatMap { $0.isEmpty ? nil : $0 } }
        // First who answers, then what: a code of another server must not go anywhere.
        if let iss = value("iss") { guard iss == attempt.server.issuer else { throw Problem.notSafe } } else if attempt.server.saysIssuer { throw Problem.notSafe }
        if value("error") != nil { throw Problem.refused }
        guard let code = value("code") else { throw Problem.wrongAnswer }
        let account = MCPAccount(resource: attempt.resource, issuer: attempt.server.issuer, tokens: attempt.server.tokens, clientID: attempt.client.id, clientSecret: attempt.client.secret, method: attempt.client.method,
                                 accessToken: "", refreshToken: nil, expires: nil, scopes: attempt.scopes)
        return try await ask(account, [("grant_type", "authorization_code"), ("code", code), ("redirect_uri", attempt.redirect), ("code_verifier", attempt.verifier)])
    }

    /// The old refresh token can be of no use afterwards: store the new account before anything else. One at a time: see `MCPTokens`.
    func refreshed(_ old: MCPAccount) async throws -> MCPAccount {
        guard let refresh = old.refreshToken else { throw Problem.signInAgain }
        return try await ask(old, [("grant_type", "refresh_token"), ("refresh_token", refresh)])
    }

    private func ask(_ account: MCPAccount, _ values: [(String, String)]) async throws -> MCPAccount {
        var http = URLRequest(url: account.tokens, timeoutInterval: 30), values = values + [("resource", account.resource)]
        http.httpMethod = "POST"
        http.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "content-type")
        http.setValue("application/json", forHTTPHeaderField: "accept")
        if account.method == "client_secret_basic", let secret = account.clientSecret {
            func plain(_ text: String) -> String { String(ChatGPTSignIn.form([("", text)]).dropFirst()) }
            http.setValue("Basic " + Data("\(plain(account.clientID)):\(plain(secret))".utf8).base64EncodedString(), forHTTPHeaderField: "authorization")
        } else {
            values.append(("client_id", account.clientID))
            if account.method == "client_secret_post", let secret = account.clientSecret { values.append(("client_secret", secret)) }
        }
        http.httpBody = Data(ChatGPTSignIn.form(values).utf8)
        let reply = try await wire.open(http), answer = (try? JSONValue(parsing: await reply.all())) ?? .null
        guard reply.status == 200 else {
            if [429, 500, 502, 503, 504].contains(reply.status) { throw AssistantProblem.busy }
            throw Problem.signInAgain
        }
        guard let token = answer["access_token"]?.string, !token.isEmpty, answer["token_type"]?.string?.lowercased() ?? "bearer" == "bearer" else { throw Problem.wrongAnswer }
        var new = account
        (new.accessToken, new.expires) = (token, answer["expires_in"]?.int.map { now().addingTimeInterval(TimeInterval($0)) })
        if let refresh = answer["refresh_token"]?.string { new.refreshToken = refresh }
        if let scope = answer["scope"]?.string { new.scopes = scope.split(separator: " ").map(String.init) }
        return new
    }
}

/// The token for one server. Two requests at the same time share one refresh.
public actor MCPTokens {
    private let signIn: MCPSignIn
    private let load: @Sendable () throws -> MCPAccount?
    /// Puts the first in the place of the second. False: another account is there now, and it stays.
    private let save: @Sendable (MCPAccount, MCPAccount) async throws -> Bool
    private let now: @Sendable () -> Date
    private let limit: Duration
    /// The last refresh. `isLate`: somebody waited for it too long, so nobody waits again.
    private var refresh: (id: Int, answer: Result<String, any Error>?, isLate: Bool)?
    /// A new account that could not be stored. The stored one can be of no use any more.
    private var unsaved: (new: MCPAccount, old: MCPAccount)?

    public init(signIn: MCPSignIn, now: @escaping @Sendable () -> Date = { .now }, limit: Duration = .seconds(30), load: @escaping @Sendable () throws -> MCPAccount?, save: @escaping @Sendable (MCPAccount, MCPAccount) async throws -> Bool) {
        (self.signIn, self.now, self.limit, self.load, self.save) = (signIn, now, limit, load, save)
    }

    /// Nil without a sign-in: some servers need none.
    public func token() async throws -> String? {
        if let refresh, refresh.answer == nil { return try await wait(refresh.id) }
        if let one = unsaved, (try? await save(one.new, one.old)) != nil { unsaved = nil }
        guard let account = try unsaved?.new ?? load() else { return nil }
        guard let expires = account.expires, expires <= now().addingTimeInterval(60), account.refreshToken != nil else { return account.accessToken }
        return try await wait(begin(account))
    }

    /// After the server refused the token `old`. False when only the person can help.
    public func renew(after old: String?) async throws -> Bool {
        if let refresh, refresh.answer == nil { return try await wait(refresh.id) != old }
        guard let account = try unsaved?.new ?? load() else { return false }
        if account.accessToken != old { return true }
        guard account.refreshToken != nil else { return false }
        _ = try await wait(begin(account))
        return true
    }

    /// It ends by itself, not with the question and not when a question waited too long: the answer can have the only good
    /// refresh token, also when it comes late.
    private func begin(_ account: MCPAccount) -> Int {
        let id = (refresh?.id ?? 0) + 1
        refresh = (id, nil, false)
        Task {
            let answer: Result<String, any Error>
            do { answer = .success(try await run(account)) } catch MCPSignIn.Problem.signInAgain { answer = .failure(MCPProblem.signIn(header: nil)) } catch { answer = .failure(error) }
            refresh = (id, answer, false)
        }
        return id
    }

    private func run(_ account: MCPAccount) async throws -> String {
        let new = try await withThrowingTaskGroup(of: MCPAccount.self) { [signIn, limit] group in
            defer { group.cancelAll() }
            group.addTask { try await signIn.refreshed(account) }
            // A server that never ends its answer. In small steps, because the time goes on while iOS holds the app.
            group.addTask {
                for _ in 0..<10 { try await Task.sleep(for: limit) }
                throw AssistantProblem.tooSlow
            }
            return try await group.next()!
        }
        unsaved = (new, account)
        guard let isThere = try? await save(new, account) else { return new.accessToken }
        unsaved = nil
        // The person signed in again or typed a token in this time.
        return isThere ? new.accessToken : try load()?.accessToken ?? ""
    }

    private func wait(_ id: Int) async throws -> String {
        let end = ContinuousClock.now + limit
        while let one = refresh, one.id == id {
            if let answer = one.answer { return try answer.get() }
            guard !one.isLate, ContinuousClock.now < end else {
                refresh?.isLate = true
                throw AssistantProblem.tooSlow
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        // It ended, and another one began.
        return try await token() ?? ""
    }
}
