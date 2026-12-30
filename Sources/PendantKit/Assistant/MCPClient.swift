import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A tool of a remote server. All of it is data from the server: it can be wrong.
public struct MCPTool: Codable, Equatable, Sendable {
    public var name: String
    public var title: String?
    public var description: String
    public var schema: JSONValue
    /// The server says that it changes nothing. Only a proposal for the person.
    public var saysItLooks: Bool

    /// The AI service gets only this one.
    public var schemaForService: JSONValue { JSONSchemaCheck.forService(schema) ?? ["type": "object"] }

    /// Changes when the server changes anything that the person or the AI saw.
    public var fingerprint: String {
        PendantPageLedger.sha256Hex(Data((["name": .string(name), "title": .string(title ?? ""), "description": .string(description), "schema": schema, "looks": .bool(saysItLooks)] as JSONValue).text.utf8))
    }

    /// Nil: the server broke a rule of the protocol, or no service would take the tool. Then it may not be used.
    init?(_ value: JSONValue) {
        guard let name = value["name"]?.string, !name.isEmpty, name.count <= 128, let schema = value["inputSchema"], JSONSchemaCheck.forService(schema) != nil, MCPHeaders.parameters(schema) != nil else { return nil }
        (self.name, self.schema, title, description) = (name, schema, value["title"]?.string ?? value["annotations"]?["title"]?.string, String((value["description"]?.string ?? "").prefix(2_000)))
        saysItLooks = value["annotations"]?["readOnlyHint"]?.bool == true
    }
}

public enum MCPProblem: Error, Equatable, Sendable {
    /// `header`: how to sign in, from the server.
    case signIn(header: String?)
    /// The sign-in is right, but the person permitted too little. A new token does not help.
    case needsMore(header: String)
    case notPermitted
    /// The server did not take the call, so the tool did not run.
    case notTaken(Int)
    /// It is no server for tools, or it speaks another version.
    case notUnderstood

    /// For the log: never an address and never a text of the server.
    public var kind: String {
        switch self {
        case .signIn: "sign-in"
        case .needsMore: "needs-more"
        case .notPermitted: "not-permitted"
        case .notTaken(let status): "not-taken-\(status)"
        case .notUnderstood: "not-understood"
        }
    }
}

/// Speaks MCP 2026-07-28 with one remote server, and 2025-11-25 with an older one. It uses only tools. It never sends a call two
/// times: an action could happen two times.
/// https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/streamable-http
public actor MCPClient {
    static let newest = "2026-07-28", older = ["2025-11-25", "2025-06-18", "2025-03-26"]
    static let mostTools = 200, mostPages = 10

    private enum Era: Equatable { case modern, older(version: String, session: String?) }

    private let address: URL
    private let wire: any AssistantWire
    private let token: @Sendable () async throws -> String?
    private var era: Era?
    private var last = 0

    public init(address: URL, wire: any AssistantWire, token: @escaping @Sendable () async throws -> String?) { (self.address, self.wire, self.token) = (address, wire, token) }

    // MARK: The list

    public func tools() async throws -> [MCPTool] {
        do { return try await list() } catch let first where era == nil && Self.canBeOlder(first) {
            // An older server wants a greeting.
            do {
                try await greet()
                return try await list()
            } catch let problem as MCPProblem where problem == .notUnderstood { throw MCPProblem.notUnderstood }
        } catch Answer.sessionIsOver {
            era = nil
            try await greet()
            return try await list()
        }
    }

    private static func canBeOlder(_ error: any Error) -> Bool {
        switch error {
        case Answer.error(let code, _): code != -32_020 // the headers are wrong: a new server
        case MCPProblem.notTaken(let status): [400, 404, 405, 406, 415].contains(status)
        case MCPProblem.notUnderstood: true
        default: false
        }
    }

    private func list() async throws -> [MCPTool] {
        var tools: [MCPTool] = [], cursor: JSONValue?
        for _ in 0..<Self.mostPages {
            var parameters: JSONValue = [:]
            parameters.set("cursor", cursor)
            let page = try await ask("tools/list", parameters)
            guard let found = page["tools"]?.array else { throw MCPProblem.notUnderstood }
            for tool in found.compactMap(MCPTool.init) where !tools.contains(where: { $0.name == tool.name }) { tools.append(tool) }
            cursor = page["nextCursor"]
            if cursor?.string == nil || tools.count >= Self.mostTools { break }
        }
        if era == nil { era = .modern }
        return Array(tools.prefix(Self.mostTools))
    }

    private func greet() async throws {
        era = .older(version: Self.older[0], session: nil)
        do {
            let (hello, headers) = try await send("initialize", ["protocolVersion": .string(Self.older[0]), "capabilities": [:], "clientInfo": Self.me])
            guard let version = hello["protocolVersion"]?.string, Self.older.contains(version) else { throw MCPProblem.notUnderstood }
            era = .older(version: version, session: headers["mcp-session-id"])
            let reply = try await wire.open(try await request(["jsonrpc": "2.0", "method": "notifications/initialized"], method: "notifications/initialized", name: nil, headers: [:]))
            guard (200..<300).contains(reply.status) else { throw MCPProblem.notTaken(reply.status) }
        } catch {
            era = nil
            throw error
        }
    }

    // MARK: A call

    /// `isKnown`: false when the tool can have run or not.
    public struct Result: Equatable, Sendable { public var text: String, isKnown: Bool }

    /// The text for the AI. An error that the server reports is a text too. When this throws something else than `MCPProblem`,
    /// nobody knows if the tool ran. `before`: runs directly before the call goes out. When it throws, nothing goes out.
    public func call(_ tool: MCPTool, _ arguments: JSONValue, before: @escaping @Sendable () async throws -> Void = {}) async throws -> Result {
        if era == nil { _ = try await tools() }
        let extra = MCPHeaders.values(arguments, tool.schema)
        do {
            let result = try await send("tools/call", ["name": .string(tool.name), "arguments": arguments], name: tool.name, headers: extra, before: before).0
            return Result(text: Self.text(result), isKnown: result["resultType"]?.string != "input_required")
        } catch Answer.error(let code, let message) {
            // With these codes, the server did not begin. All others can come in the middle.
            let didNotRun = [-32_700, -32_600, -32_601, -32_602, -32_020, -32_022].contains(code)
            return Result(text: "The server gave an error (\(code)): \(message.prefix(500))" + (didNotRun ? "" : "\nThe tool may have run. Do not try it again."), isKnown: didNotRun)
        } catch Answer.sessionIsOver {
            era = nil
            throw MCPProblem.notTaken(404)
        } catch MCPProblem.notUnderstood {
            // It answered something, so it can have run.
            throw AssistantProblem.unreadable
        }
    }

    static func text(_ result: JSONValue) -> String {
        if result["resultType"]?.string == "input_required" { return "The server asked a question before it could finish. This app cannot answer such questions. The tool did not finish." }
        var parts = (result["content"]?.array ?? []).map { part -> String in
            switch part["type"]?.string {
            case "text": part["text"]?.string ?? ""
            case "resource": part["resource"]?["text"]?.string ?? "[A file that cannot be shown]"
            case "resource_link": "[A link to: \(part["title"]?.string ?? part["name"]?.string ?? "a file")]"
            case let type: "[\(type ?? "Something") that cannot be shown]"
            }
        }.filter { !$0.isEmpty }
        if parts.isEmpty, let value = result["structuredContent"] { parts = [value.text] }
        let text = parts.isEmpty ? "The tool gave no text." : parts.joined(separator: "\n")
        return result["isError"]?.bool == true ? "The tool reported an error: " + text : text
    }

    // MARK: One request

    private enum Answer: Error { case error(Int, String), sessionIsOver }
    private static let me: JSONValue = ["name": "Chinwaggle", "version": "1"]

    private func ask(_ method: String, _ parameters: JSONValue, name: String? = nil, headers: [String: String] = [:]) async throws -> JSONValue { try await send(method, parameters, name: name, headers: headers).0 }

    private func send(_ method: String, _ parameters: JSONValue, name: String? = nil, headers: [String: String] = [:], before: (@Sendable () async throws -> Void)? = nil) async throws -> (JSONValue, [String: String]) {
        last += 1
        let id = last, isOlder = if case .older? = era { true } else { false }
        var parameters = parameters
        if !isOlder {
            parameters.set("_meta", ["io.modelcontextprotocol/protocolVersion": .string(Self.newest), "io.modelcontextprotocol/clientInfo": Self.me, "io.modelcontextprotocol/clientCapabilities": [:]])
        }
        let http = try await request(["jsonrpc": "2.0", "id": .int(id), "method": .string(method), "params": parameters], method: method, name: name, headers: headers)
        // After the token, which can take long.
        try await before?()
        try Task.checkCancellation()
        let secret = http.value(forHTTPHeaderField: "authorization").map { String($0.dropFirst("Bearer ".count)) }
        /// A short one would also be a part of normal words.
        func safe(_ value: JSONValue) -> JSONValue { if let secret, secret.count >= 8 { value.hiding(secret) } else { value } }
        let reply = try await wire.open(http)
        guard reply.status == 200 else {
            switch reply.status {
            case 401: throw MCPProblem.signIn(header: reply.headers["www-authenticate"])
            case 403:
                // "insufficient_scope": the person signs in again and permits more.
                if let header = reply.headers["www-authenticate"], header.contains("insufficient_scope") { throw MCPProblem.needsMore(header: header) }
                throw MCPProblem.notPermitted
            case 404: if case .older(_, .some)? = era { throw Answer.sessionIsOver }
            // Something between can have lost the answer.
            case 408, 500...: throw AssistantProblem.busy
            // Taken, or sent to another place: the tool can have run.
            case 200..<400 where before != nil: throw AssistantProblem.unreadable
            default: break
            }
            if let error = (try? JSONValue(parsing: await reply.all())).map(safe)?["error"], let code = error["code"]?.int { throw Answer.error(code, error["message"]?.string ?? "") }
            throw MCPProblem.notTaken(reply.status)
        }
        let message = safe(try await Self.answer(reply, id: id))
        if let error = message["error"] { throw Answer.error(error["code"]?.int ?? 0, error["message"]?.string ?? "") }
        guard let result = message["result"] else { throw MCPProblem.notUnderstood }
        return (result, reply.headers)
    }

    private func request(_ body: JSONValue, method: String, name: String?, headers: [String: String]) async throws -> URLRequest {
        var http = URLRequest(url: address, timeoutInterval: 60)
        http.httpMethod = "POST"
        http.httpBody = try body.encoded()
        http.setValue("application/json", forHTTPHeaderField: "content-type")
        http.setValue("application/json, text/event-stream", forHTTPHeaderField: "accept")
        if let token = try await token() { http.setValue("Bearer \(token)", forHTTPHeaderField: "authorization") }
        if case .older(let version, let session)? = era {
            if method != "initialize" { http.setValue(version, forHTTPHeaderField: "mcp-protocol-version") }
            if let session { http.setValue(session, forHTTPHeaderField: "mcp-session-id") }
        } else {
            http.setValue(Self.newest, forHTTPHeaderField: "mcp-protocol-version")
            http.setValue(method, forHTTPHeaderField: "mcp-method")
            if let name { http.setValue(MCPHeaders.encoded(name), forHTTPHeaderField: "mcp-name") }
            for (name, value) in headers { http.setValue(value, forHTTPHeaderField: name) }
        }
        return http
    }

    /// One JSON object, or a stream whose last message is the answer.
    private static func answer(_ reply: AssistantReply, id: Int) async throws -> JSONValue {
        guard reply.headers["content-type"]?.lowercased().hasPrefix("text/event-stream") == true else {
            guard let message = try? JSONValue(parsing: await reply.all(limit: 4_000_000)) else { throw MCPProblem.notUnderstood }
            return message
        }
        var lines = EventLines(), size = 0
        func mine(_ messages: [String]) -> JSONValue? {
            messages.lazy.compactMap { try? JSONValue(parsing: $0) }.first { $0["id"]?.int == id && $0["method"] == nil }
        }
        for try await piece in reply.body {
            size += piece.count
            guard size <= 4_000_000 else { throw AssistantProblem.unreadable }
            if let found = mine(lines.take(piece)) { return found }
        }
        if let found = mine(lines.end()) { return found }
        throw AssistantProblem.cut
    }
}

/// Some values go into the headers too.
enum MCPHeaders {
    /// The path of each marked parameter and the name of its header. Nil: a mark breaks the rules.
    static func parameters(_ schema: JSONValue) -> [(path: [String], header: String)]? {
        var found: [(path: [String], header: String)] = []
        func isRight(_ value: JSONValue, _ path: [String]?) -> Bool {
            if case .array(let all) = value { return all.allSatisfy { isRight($0, nil) } }
            guard case .object(let fields) = value else { return true }
            if let mark = fields["x-mcp-header"] {
                guard let path, !path.isEmpty, let name = mark.string, !name.isEmpty, name.utf8.allSatisfy(isToken), let type = fields["type"]?.string, ["integer", "string", "boolean"].contains(type),
                      !found.contains(where: { $0.header.lowercased() == "mcp-param-\(name.lowercased())" }) else { return false }
                found.append((path, "Mcp-Param-\(name)"))
            }
            for (key, inner) in fields.sorted(by: { $0.key < $1.key }) where key != "x-mcp-header" {
                if key == "properties", let path, case .object(let all) = inner {
                    // Names of parameters, not words of the schema.
                    guard all.sorted(by: { $0.key < $1.key }).allSatisfy({ isRight($0.value, path + [$0.key]) }) else { return false }
                } else if !["enum", "const", "default", "examples"].contains(key) {
                    guard isRight(inner, nil) else { return false }
                }
            }
            return true
        }
        return isRight(schema, []) ? found : nil
    }

    static func values(_ arguments: JSONValue, _ schema: JSONValue) -> [String: String] {
        var headers: [String: String] = [:]
        for (path, header) in parameters(schema) ?? [] {
            switch path.reduce(Optional(arguments), { $0?[$1] }) {
            case .string(let value): headers[header] = encoded(value)
            case .bool(let value): headers[header] = value ? "true" : "false"
            case let value?: if let number = value.int { headers[header] = String(number) }
            case nil: break
            }
        }
        return headers
    }

    /// Text that is not plain would break the header, or make a second one.
    static func encoded(_ value: String) -> String {
        let isPlain = value.utf8.allSatisfy { $0 == 0x09 || (0x20...0x7E).contains($0) } && value.first != " " && value.last != " " && value.first != "\t" && value.last != "\t"
        return isPlain && !(value.hasPrefix("=?base64?") && value.hasSuffix("?=")) ? value : "=?base64?\(Data(value.utf8).base64EncodedString())?="
    }

    private static func isToken(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "0")...UInt8(ascii: "9"): true
        default: "!#$%&'*+-.^_`|~".utf8.contains(byte)
        }
    }
}
