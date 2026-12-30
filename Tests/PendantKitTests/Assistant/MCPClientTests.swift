import Foundation
import Synchronization
import XCTest
@testable import PendantKit

final class MCPClientTests: XCTestCase {
    private let address = URL(string: "https://tools.example.com/mcp")!
    private func client(_ wire: FalseWire) -> MCPClient { MCPClient(address: address, wire: wire) { "secret" } }
    private func answer(_ id: Int, _ result: String) -> String { #"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}"# }
    private let list = #"{"resultType":"complete","tools":[{"name":"look","title":"Look","description":"Looks","inputSchema":{"type":"object","properties":{"place":{"type":"string","x-mcp-header":"Place"}}},"annotations":{"readOnlyHint":true}}]}"#
    private func body(_ request: URLRequest) throws -> JSONValue { try JSONValue(parsing: XCTUnwrap(request.httpBody)) }

    func testANewServer() async throws {
        let wire = FalseWire([.init(text: answer(1, list)), .init(text: answer(2, #"{"content":[{"type":"text","text":"Tea"},{"type":"image","data":"x"}]}"#))])
        let client = client(wire), tools = try await client.tools(), tool = try XCTUnwrap(tools.first)
        XCTAssertTrue(tool.saysItLooks)
        let text = try await client.call(tool, ["place": "Zürich"])
        XCTAssertEqual(text.text, "Tea\n[image that cannot be shown]")
        let call = wire.requests[1]
        XCTAssertEqual(call.url, address)
        XCTAssertEqual(call.value(forHTTPHeaderField: "authorization"), "Bearer secret")
        XCTAssertEqual(call.value(forHTTPHeaderField: "mcp-protocol-version"), "2026-07-28")
        XCTAssertEqual(call.value(forHTTPHeaderField: "mcp-method"), "tools/call")
        XCTAssertEqual(call.value(forHTTPHeaderField: "mcp-name"), "look")
        XCTAssertEqual(call.value(forHTTPHeaderField: "mcp-param-place"), "=?base64?WsO8cmljaA==?=")
        XCTAssertEqual(try body(call)["params"]?["_meta"]?["io.modelcontextprotocol/protocolVersion"], "2026-07-28")
    }

    func testAnOlderServerGetsAGreeting() async throws {
        let wire = FalseWire([.init(status: 400, text: "Bad Request: no session"), .init(text: answer(2, #"{"protocolVersion":"2025-06-18","capabilities":{"tools":{}}}"#), headers: ["mcp-session-id": "s1"]),
                              .init(status: 202, text: ""), .init(text: answer(3, list)), .init(text: answer(4, #"{"content":[{"type":"text","text":"Tea"}]}"#))])
        let client = client(wire), tools = try await client.tools()
        let text = try await client.call(tools[0], ["place": "Pune"])
        XCTAssertEqual(text.text, "Tea")
        XCTAssertEqual(try wire.requests.map { try body($0)["method"]?.string }, ["tools/list", "initialize", "notifications/initialized", "tools/list", "tools/call"])
        let call = wire.requests[4]
        XCTAssertEqual(call.value(forHTTPHeaderField: "mcp-session-id"), "s1")
        XCTAssertEqual(call.value(forHTTPHeaderField: "mcp-protocol-version"), "2025-06-18")
        XCTAssertNil(call.value(forHTTPHeaderField: "mcp-method"))
        XCTAssertNil(try body(call)["params"]?["_meta"])
    }

    func testACallIsNeverSentTwoTimes() async throws {
        for (status, isLost) in [(500, true), (504, true), (202, true), (204, true), (303, true), (307, true), (400, false), (404, false), (403, false)] {
            let wire = FalseWire([.init(text: answer(1, list)), .init(status: status, text: ""), .init(text: answer(3, "{}"))])
            let client = client(wire), tools = try await client.tools()
            do {
                _ = try await client.call(tools[0], [:])
                XCTFail("\(status)")
            } catch { XCTAssertEqual(error is MCPProblem, !isLost, "\(status)") } // `MCPProblem`: it did not run
            XCTAssertEqual(wire.requests.count, 2, "\(status)")
        }
    }

    func testAnErrorInTheMiddleOfACallIsNotKnown() async throws {
        for (code, isKnown) in [(-32_603, false), (-32_000, false), (0, false), (-32_602, true), (-32_601, true)] {
            let wire = FalseWire([.init(text: answer(1, list)), .init(text: #"{"jsonrpc":"2.0","id":2,"error":{"code":\#(code),"message":"no"}}"#)])
            let client = client(wire), tools = try await client.tools(), result = try await client.call(tools[0], [:])
            XCTAssertEqual(result.isKnown, isKnown, "\(code)")
        }
    }

    func testTheLastCheckComesAfterTheTokenAndStopsTheCall() async throws {
        struct No: Error {}
        let wire = FalseWire([.init(text: answer(1, list)), .init(text: answer(2, "{}"))]), order = Mutex<[String]>([])
        let client = MCPClient(address: address, wire: wire) { order.withLock { $0.append("token") }; return "secret" }
        let tools = try await client.tools()
        do {
            _ = try await client.call(tools[0], [:]) { order.withLock { $0.append("check") }; throw No() }
            XCTFail("it went out")
        } catch { XCTAssertTrue(error is No) }
        XCTAssertEqual(order.withLock { $0 }, ["token", "token", "check"])
        XCTAssertEqual(wire.requests.count, 1)
    }

    func testAStreamThatIsCutIsLost() async throws {
        let wire = FalseWire([.init(text: answer(1, list)), .init(text: "data: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\"}\n\n", headers: ["content-type": "text/event-stream"])])
        let client = client(wire), tools = try await client.tools()
        do {
            _ = try await client.call(tools[0], [:])
            XCTFail("no answer came")
        } catch { XCTAssertEqual(error as? AssistantProblem, .cut) }
    }

    func testAnAnswerInAStream() async throws {
        let text = "event: message\ndata: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\"}\n\ndata: {\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"sampling/createMessage\"}\n\ndata: \(answer(1, list))\n\n"
        let tools = try await client(FalseWire([.init(text: text, headers: ["content-type": "text/event-stream; charset=utf-8"])])).tools()
        XCTAssertEqual(tools.map(\.name), ["look"])
    }

    func testAServerThatWantsASignIn() async {
        do {
            _ = try await client(FalseWire([.init(status: 401, text: "", headers: ["www-authenticate": "Bearer resource_metadata=\"https://tools.example.com/x\""])])).tools()
            XCTFail("it needs a sign-in")
        } catch { XCTAssertEqual(error as? MCPProblem, .signIn(header: "Bearer resource_metadata=\"https://tools.example.com/x\"")) }
    }

    func testQuestionsAndErrorsOfTheServerAreText() {
        XCTAssertTrue(MCPClient.text(["resultType": "input_required", "inputRequests": [:]]).contains("did not finish"))
        XCTAssertEqual(MCPClient.text(["isError": true, "content": [["type": "text", "text": "No"]]]), "The tool reported an error: No")
        XCTAssertEqual(MCPClient.text(["structuredContent": ["a": 1]]), #"{"a":1}"#)
        XCTAssertEqual(MCPClient.text([:]), "The tool gave no text.")
    }

    func testAChangedToolHasAnotherFingerprint() throws {
        func tool(_ description: String, _ schema: String = #"{"type":"object"}"#) throws -> MCPTool { try XCTUnwrap(MCPTool(JSONValue(parsing: #"{"name":"a","description":"\#(description)","inputSchema":\#(schema)}"#))) }
        XCTAssertEqual(try tool("Looks").fingerprint, try tool("Looks").fingerprint)
        XCTAssertNotEqual(try tool("Looks").fingerprint, try tool("Deletes").fingerprint)
        XCTAssertNotEqual(try tool("Looks").fingerprint, try tool("Looks", #"{"type":"object","properties":{"to":{"type":"string"}}}"#).fingerprint)
    }

    func testAToolThatNoServiceWouldTakeIsNotUsed() {
        func isUsed(_ schema: JSONValue) -> Bool { MCPTool(["name": "a", "inputSchema": schema]) != nil }
        let deep = (0..<20).reduce(["type": "string"] as JSONValue) { one, _ in ["type": "object", "properties": ["a": one]] }
        let wrong: [JSONValue] = [["type": "object", "properties": ["a b": ["type": "string"]]], ["type": "object", "properties": ["a": ["type": "strin"]]], ["type": "object", "properties": ["a": ["$ref": "#/$defs/no"]]],
                                  ["type": "object", "properties": ["a": ["$ref": "https://example.com/a"]]], ["type": "object", "$ref": "#"], ["type": "object", "properties": ["a": ["$ref": "#/properties/b"], "b": ["$ref": "#/properties/a"]]],
                                  ["type": "object", "properties": ["a": ["$ref": "#/then/properties/b"]], "then": ["properties": ["b": ["type": "string"]]]],
                                  ["type": "object", "description": .string(String(repeating: "a", count: 20_001))], deep]
        for schema in wrong { XCTAssertFalse(isUsed(schema), String(schema.text.prefix(80))) }
        XCTAssertTrue(isUsed(["type": "object"]))
        XCTAssertTrue(isUsed(["type": "object", "additionalProperties": false, "required": ["a"], "$defs": ["b": ["type": ["string", "null"]]],
                              "properties": ["a": ["$ref": "#/$defs/b"], "c": ["type": "array", "items": ["anyOf": [["type": "string"], ["type": "integer"]]]]]]))
    }

    func testAServiceGetsOnlyTheWordsThatItKnows() {
        let odd: JSONValue = ["type": "object", "nullable": true, "anyOf": [["required": ["a"]]], "if": ["type": "strin"], "required": ["a", "a"], "properties": [
            "a": ["type": "integer", "minimum": 0, "exclusiveMinimum": true, "x-mcp-header": "A"], "b": ["type": "string", "minLength": "1", "pattern": "(", "enum": []], "c": ["anyOf": []],
            "d": ["anyOf": [["type": "string"], ["type": "null"]]], "e": ["$ref": "#/properties/d/anyOf/0"], "type": ["type": "string"]]]
        XCTAssertEqual(JSONSchemaCheck.forService(odd), ["type": "object", "required": ["a"], "properties": [
            "a": ["type": "integer", "minimum": 0], "b": ["type": "string"], "c": [:], "d": ["anyOf": [["type": "string"], ["type": "null"]]], "e": ["$ref": "#/properties/d/anyOf/0"], "type": ["type": "string"]]])
    }

    func testTheTokenInAnAnswerDoesNotReachTheAI() {
        let answer: JSONValue = ["content": [["type": "text", "text": "You sent: Bearer secret-token-1"]], "secret-token-1": 1]
        XCTAssertEqual(answer.hiding("secret-token-1"), ["content": [["type": "text", "text": "You sent: Bearer [token]"]], "[token]": 1])
    }

    func testTheCardShowsLettersThatOnlyLookLatin() {
        for (text, wanted) in [("\u{430}sha@example.com", "⟨U+430⟩sha@example.com"), ("\u{430}\u{430}@example.com", "⟨U+430⟩⟨U+430⟩@example.com"), ("p\u{3BF}st", "p⟨U+3BF⟩st")] { XCTAssertEqual(AssistantApproval.shown(text), wanted) }
        for text in ["Привет, Asha", "USB-кабель", "καλημέρα Asha", "5 μm, 10 kΩ", "т.е. завтра"] { XCTAssertEqual(AssistantApproval.shown(text), text) }
        XCTAssertTrue(AssistantApproval.shown("a" + String(repeating: "\u{301}", count: 9)).contains("⟨U+301⟩"))
        XCTAssertEqual(AssistantApproval.lines(["": "x", "a\nb": "5", "c": 5, "d": "", "e": "true"]).map { "\($0.name)=\($0.value)" }, ["(no name)=x", "a b=\"5\"", "c=5", "d=\"\"", "e=\"true\""])
    }

    func testTheCardShowsSignsWithoutAPicture() {
        func isSame(_ text: String) -> Bool { AssistantApproval.shown(text) == text }
        for text in ["Tea?\n\tNow", "👩‍👩‍👧 ❤️‍🔥 1️⃣ ☕️ 👍🏽", "क्‍ष क्‌ष", "می‌خواهم", "Tée"] { XCTAssertTrue(isSame(text), text) }
        for hidden in ["\u{FE00}", "\u{E0101}", "\u{34F}", "\u{3164}", "\u{200B}", "\u{202E}", "\u{2800}", "\u{2003}", "\u{200D}", "\u{200C}", "\u{FE0F}", "\u{E0041}"] {
            for text in ["Tea\(hidden)?", "Tea\(hidden)\(hidden)", "☕️\(hidden)\(hidden)"] { XCTAssertFalse(isSame(text), "\(hidden.unicodeScalars.map(\.value)) \(text)") }
        }
        XCTAssertEqual(AssistantApproval.shown("a\u{3164}"), "a⟨U+3164⟩")
    }

    func testAToolWithAWrongHeaderMarkIsNotUsed() throws {
        func isTaken(_ properties: String) throws -> Bool { MCPTool(try JSONValue(parsing: #"{"name":"a","inputSchema":{"type":"object","properties":\#(properties)}}"#)) != nil }
        XCTAssertTrue(try isTaken(#"{"x-mcp-header":{"type":"string"}}"#)) // a parameter can have this name
        XCTAssertTrue(try isTaken(#"{"a":{"type":"object","properties":{"b":{"type":"integer","x-mcp-header":"B"}}}}"#))
        for wrong in [#"{"a":{"type":"string","x-mcp-header":""}}"#, #"{"a":{"type":"string","x-mcp-header":"A\r\nCookie"}}"#, #"{"a":{"type":"number","x-mcp-header":"A"}}"#,
                      #"{"a":{"type":"string","x-mcp-header":"A"},"b":{"type":"string","x-mcp-header":"a"}}"#, #"{"a":{"type":"array","items":{"type":"string","x-mcp-header":"A"}}}"#] {
            XCTAssertFalse(try isTaken(wrong), wrong)
        }
    }

    func testHeaderValues() {
        for (value, header) in ["us-west1": "us-west1", " padded ": "=?base64?IHBhZGRlZCA=?=", "line1\nline2": "=?base64?bGluZTEKbGluZTI=?=", "=?base64?literal?=": "=?base64?PT9iYXNlNjQ/bGl0ZXJhbD89?="] {
            XCTAssertEqual(MCPHeaders.encoded(value), header)
        }
    }
}
