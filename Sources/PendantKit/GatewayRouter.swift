import Domain
import Foundation

/// The HTTP contract of the gateway (docs/GATEWAY.md), without the network.
struct GatewayRouter: HTTPRouter {
    private enum Route { case hello, connect, decision(String), changes, item(UUID), audio(UUID), devices, mcp }

    let port: Int
    let service: GatewayService
    let clients: GatewayClients

    private static func split(_ target: String) -> (path: [String], query: [String: String])? {
        guard let parts = URLComponents(string: target), parts.host == nil else { return nil }
        return (parts.path.split(separator: "/", omittingEmptySubsequences: false).dropFirst().map(String.init),
                Dictionary((parts.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { $1 }))
    }

    private static func route(_ target: String) -> (route: Route, method: String)? {
        guard let path = split(target)?.path else { return nil }
        if path == ["mcp"] { return (.mcp, "POST") }
        guard path.first == "v2" else { return nil }
        switch Array(path.dropFirst()) {
        case ["hello"]: return (.hello, "GET")
        case ["connect"]: return (.connect, "POST")
        case ["changes"]: return (.changes, "GET")
        case ["devices"]: return (.devices, "GET")
        case let rest where rest.count == 2 && rest[0] == "connect": return (.decision(rest[1]), "GET")
        case let rest where (2...3).contains(rest.count) && rest[0] == "items":
            guard let id = UUID(uuidString: rest[1]) else { return nil }
            if rest.count == 2 { return (.item(id), "GET") }
            return rest[2] == "audio" ? (.audio(id), "GET") : nil
        default: return nil
        }
    }

    private static func token(_ head: HTTPRequestHead) -> String? {
        guard let text = head.headers["authorization"], text.lowercased().hasPrefix("bearer ") else { return nil }
        return text.dropFirst("bearer ".count).trimmingCharacters(in: .whitespaces)
    }

    func refusal(_ head: HTTPRequestHead) -> HTTPAnswer? {
        // A web page in a browser can send requests to this address. It cannot leave out these two.
        guard head.headers["origin"] == nil, ["127.0.0.1:\(port)", "localhost:\(port)"].contains(head.headers["host"]?.lowercased()) else {
            return problem(403, "This address is only for apps on this Mac.")
        }
        guard let (route, method) = Self.route(head.target) else { return problem(404, "There is nothing here.") }
        guard head.method == method else {
            var answer = problem(405, "Use \(method).")
            answer.headers["Allow"] = method
            return answer
        }
        let limit: Int
        switch route {
        case .connect: limit = 16 * 1024
        case .mcp: limit = 1024 * 1024
        default: limit = 0
        }
        if case .connect = route {} else if case .decision = route {} else if Self.token(head).flatMap(clients.client(token:)) == nil { return Self.answer(.unauthorized) }
        guard let length = head.contentLength ?? (method == "GET" ? 0 : nil), length >= 0 else { return problem(400, "Content-Length is missing or wrong.") }
        return length <= limit ? nil : problem(413, "The request is too large.")
    }

    func answer(_ head: HTTPRequestHead, body: Data) async -> HTTPAnswer {
        do {
            guard let (route, _) = Self.route(head.target) else { throw GatewayProblem.notFound }
            switch route {
            case .connect: return try connect(body, token: Self.token(head))
            case .decision(let id): return try decision(id)
            default: break
            }
            guard let client = Self.token(head).flatMap(clients.client(token:)) else { throw GatewayProblem.unauthorized }
            clients.contact(client.id)
            switch route {
            case .hello:
                return json(Hello(libraryId: await service.libraryID, client: .init(id: client.id, name: client.name), scopes: Self.names(client.scopes)))
            case .changes:
                let query = Self.split(head.target)?.query ?? [:]
                let page = try await service.changes(for: client.id, since: query["since"], limit: try number(query["limit"], 100), wait: try number(query["wait"], 0))
                return json(Changes(changes: page.changes, cursor: page.cursor.text, more: page.more))
            case .item(let id):
                return HTTPAnswer(status: 200, headers: Self.jsonHeaders, body: .data(try await service.item(id, for: client.id)))
            case .audio(let id):
                return HTTPAnswer(status: 200, headers: ["Content-Type": "audio/mp4"], body: .file(try await service.audio(id, for: client.id)))
            case .devices:
                return json(["devices": try await service.devices(for: client.id).map(Device.init)])
            case .mcp:
                if let version = head.headers["mcp-protocol-version"], !MCPServer.versions.contains(version) { throw GatewayProblem.badRequest("This MCP version is not known.") }
                guard let reply = try await service.mcp(body, for: client.id) else { return HTTPAnswer(status: 202) }
                return HTTPAnswer(status: 200, headers: Self.jsonHeaders, body: .data(reply))
            case .connect, .decision: throw GatewayProblem.notFound
            }
        } catch {
            return Self.answer(error as? GatewayProblem ?? .unavailable)
        }
    }

    private func number(_ text: String?, _ usual: Int) throws -> Int {
        guard let text else { return usual }
        guard let number = Int(text), number >= 0 else { throw GatewayProblem.badRequest("limit and wait are whole numbers.") }
        return number
    }

    // MARK: - Connect

    private struct Ask: Decodable { let name: String; let scopes: [String] }

    private struct Connection: Encodable {
        let status: String
        var id: String?
        var code: String?
        var expiresAt: Date?
        var client: Hello.Client?
        var scopes: [String]?
        var token: String?
    }

    private func connect(_ body: Data, token: String?) throws -> HTTPAnswer {
        guard let ask = try? JSONDecoder().decode(Ask.self, from: body) else { throw GatewayProblem.badRequest("Send a name and a list of scopes.") }
        let scopes = ask.scopes.compactMap(GatewayScope.init)
        guard scopes.count == ask.scopes.count else { throw GatewayProblem.badRequest("One of the scopes is not known.") }
        do {
            let request = try clients.ask(name: ask.name, scopes: Set(scopes), token: token)
            return json(Connection(status: "waiting", id: request.id, code: request.code, expiresAt: request.expiresAt, scopes: Self.names(request.scopes)), status: 202)
        } catch GatewayClients.Problem.anotherWaits {
            return problem(503, "Another app waits for the owner. Try again later.")
        } catch GatewayClients.Problem.noName {
            throw GatewayProblem.badRequest("The name is empty.")
        } catch GatewayClients.Problem.wrongToken {
            throw GatewayProblem.unauthorized
        }
    }

    private func decision(_ id: String) throws -> HTTPAnswer {
        switch try clients.answer(id) {
        case .waiting: json(Connection(status: "waiting"), status: 202)
        case .denied: json(Connection(status: "denied"))
        case .allowed(let client, let token):
            json(Connection(status: "allowed", client: .init(id: client.id, name: client.name), scopes: Self.names(client.scopes), token: token))
        case .unknown: throw GatewayProblem.notFound
        }
    }

    // MARK: - Answers

    private struct Hello: Encodable {
        struct Client: Encodable { let id: UUID, name: String }
        let contract = 2
        let libraryId: UUID
        let client: Client
        let scopes: [String]
    }

    private struct Changes: Encodable { let changes: [GatewayChange], cursor: String, more: Bool }

    private struct Device: Encodable {
        let id, kind, name: String
        @Nullable var connected: Bool?
        @Nullable var lastContact: Date?
        init(_ device: GatewayDevice) {
            (id, kind, name) = (device.id, device.kind, device.name)
            _connected = Nullable(wrappedValue: device.connected)
            _lastContact = Nullable(wrappedValue: device.lastContact)
        }
    }

    private struct Problem: Encodable {
        struct Text: Encodable { let code, message: String }
        let error: Text
    }

    private static func names(_ scopes: Set<GatewayScope>) -> [String] { GatewayScope.allCases.filter(scopes.contains).map(\.rawValue) }
    /// Nothing between the app and the Mac may keep a copy.
    private static let jsonHeaders = ["Content-Type": "application/json", "Cache-Control": "no-store"]

    private func json(_ value: some Encodable, status: Int = 200) -> HTTPAnswer { Self.json(value, status: status) }

    private static func json(_ value: some Encodable, status: Int) -> HTTPAnswer {
        HTTPAnswer(status: status, headers: jsonHeaders, body: .data((try? GatewayItem.encoder.encode(value)) ?? Data()))
    }

    func problem(_ status: Int, _ text: String) -> HTTPAnswer { Self.problem(status, text) }

    private static func problem(_ status: Int, _ text: String) -> HTTPAnswer {
        let codes = [400: "bad_request", 401: "unauthorized", 403: "forbidden", 404: "not_found", 405: "wrong_method", 410: "unknown_cursor", 413: "too_large", 503: "unavailable"]
        return json(Problem(error: .init(code: codes[status] ?? "error", message: text)), status: status)
    }

    private static func answer(_ found: GatewayProblem) -> HTTPAnswer {
        switch found {
        case .badRequest(let text): return problem(400, text)
        case .unauthorized:
            var answer = problem(401, "The token is missing, wrong or removed.")
            answer.headers["WWW-Authenticate"] = "Bearer"
            return answer
        case .scope(let scope): return problem(403, "The owner did not allow \(scope.rawValue).")
        case .notFound: return problem(404, "There is no such item for this app.")
        case .unknownCursor: return problem(410, "This cursor is not known. Start again without a cursor.")
        case .unavailable: return problem(503, "The library cannot be read now. Try again later.")
        }
    }
}
