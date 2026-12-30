import Foundation
import XCTest
@testable import PendantKit

final class AssistantServiceTests: XCTestCase {
    private let tool = AssistantToolSpec(name: "look", description: "Looks.", schema: ["type": "object", "properties": ["words": ["type": "string"]], "required": ["words"]])

    private func request(_ items: [AssistantItem] = [.question("Hello", pictures: [])], model: String = "claude-opus-5-6", web: Bool = false) -> AssistantRequest {
        AssistantRequest(model: model, instructions: "Be short.", items: items, tools: [tool], searchesWeb: web)
    }

    // MARK: Claude

    private let claudeTools = sse(
        #"{"type":"message_start","message":{"content":[]}}"#, #"{"type":"ping"}"#,
        #"{"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":"","signature":""}}"#,
        #"{"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"abc"}}"#, #"{"type":"content_block_stop","index":0}"#,
        #"{"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}"#,
        #"{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"One é"}}"#,
        #"{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":" moment"}}"#, #"{"type":"content_block_stop","index":1}"#,
        #"{"type":"content_block_start","index":2,"content_block":{"type":"tool_use","id":"t1","name":"look","input":{}}}"#,
        #"{"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"{\"words\":"}}"#,
        #"{"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"\"tea\"}"}}"#, #"{"type":"content_block_stop","index":2}"#,
        #"{"type":"message_delta","delta":{"stop_reason":"tool_use"}}"#, #"{"type":"message_stop"}"#)

    func testClaudeStreamCutAtAnyByte() async throws {
        for size in [1, 2, 3, 50, 100_000] {
            let wire = FalseWire([.init(text: claudeTools, size: size)])
            let (events, problem) = await all(ClaudeService(wire: wire) { "key" }.answer(request()))
            XCTAssertNil(problem)
            XCTAssertEqual(events, [.text("One é"), .text(" moment"), .ended(.tools, calls: [.init(id: "t1", name: "look", arguments: ["words": "tea"])], replay: [
                ["type": "thinking", "thinking": "", "signature": "abc"], ["type": "text", "text": "One é moment"], ["type": "tool_use", "id": "t1", "name": "look", "input": ["words": "tea"]]
            ])])
        }
    }

    func testAStreamWithoutItsEndIsCut() async {
        let half = String(claudeTools.prefix(claudeTools.count - 60))
        let (events, problem) = await all(ClaudeService(wire: FalseWire([.init(text: half)])) { "key" }.answer(request()))
        XCTAssertEqual(problem, .cut)
        XCTAssertFalse(events.contains { if case .ended = $0 { true } else { false } })
    }

    func testClaudeRequest() throws {
        let http = try ClaudeService.http(request([.question("What is this?", pictures: [Data([1, 2])]), .replay([["type": "text", "text": "Tea."]]), .question("Sure?", pictures: [])], web: true), key: "secret")
        XCTAssertEqual(http.value(forHTTPHeaderField: "x-api-key"), "secret")
        XCTAssertEqual(http.value(forHTTPHeaderField: "anthropic-beta"), "server-side-fallback-2026-07-01")
        let body = try JSONValue(parsing: http.httpBody!)
        XCTAssertEqual(body["fallbacks"], "default")
        XCTAssertEqual(body["output_config"], ["effort": "low"])
        XCTAssertNil(body["thinking"])
        XCTAssertNil(body["temperature"])
        XCTAssertEqual(body["messages"]?.array?.map { $0["role"]?.string }, ["user", "assistant", "user"])
        XCTAssertEqual(body["messages"]?.array?[0]["content"]?.array?[0]["source"]?["data"], "AQI=")
        XCTAssertEqual(body["tools"]?.array?.map { $0["name"]?.string }, ["look", "web_search"])
        XCTAssertFalse(body.text.contains("secret"))
    }

    func testHaikuHasNoFallback() throws {
        let http = try ClaudeService.http(request(model: "claude-haiku-5-5"), key: "k")
        XCTAssertNil(http.value(forHTTPHeaderField: "anthropic-beta"))
        XCTAssertNil(try JSONValue(parsing: http.httpBody!)["fallbacks"])
    }

    /// Two steps of one side are one message: the service refuses a history in another shape.
    func testClaudeJoinsTheStepsOfOneSide() throws {
        let body = ClaudeService.body(request([.question("a", pictures: []), .replay([["type": "text", "text": "b"]]), .replay([["type": "text", "text": "c"]]),
                                               .results([.init(callID: "1", text: "x"), .init(callID: "2", text: "y", isError: true)])]))
        let messages = try XCTUnwrap(body["messages"]?.array)
        XCTAssertEqual(messages.map { $0["content"]?.array?.count }, [1, 2, 2])
        XCTAssertEqual(messages[2]["content"]?.array?[1]["is_error"], true)
    }

    func testBrokenArgumentsAreNoCall() async {
        let text = sse(#"{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"t1","name":"look","input":{}}}"#,
                       #"{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\"wor"}}"#, #"{"type":"content_block_stop","index":0}"#,
                       #"{"type":"message_delta","delta":{"stop_reason":"tool_use"}}"#, #"{"type":"message_stop"}"#)
        let (events, _) = await all(ClaudeService(wire: FalseWire([.init(text: text)])) { "key" }.answer(request()))
        XCTAssertEqual(events, [.ended(.tools, calls: [.init(id: "t1", name: "look", arguments: nil)], replay: [["type": "tool_use", "id": "t1", "name": "look", "input": [:]]])])
    }

    /// A call that is not finished, because the text became too long, never runs.
    func testNoCallsWhenTheAnswerIsTooLong() async {
        let text = claudeTools.replacingOccurrences(of: #""stop_reason":"tool_use""#, with: #""stop_reason":"max_tokens""#)
        let (events, _) = await all(ClaudeService(wire: FalseWire([.init(text: text)])) { "key" }.answer(request()))
        guard case .ended(.tooLong, let calls, _)? = events.last else { return XCTFail("\(events)") }
        XCTAssertEqual(calls, [])
    }

    func testClaudeProblems() {
        func problem(_ status: Int, _ type: String, _ message: String = "") -> AssistantProblem {
            ClaudeService.problem(status, Data(#"{"type":"error","error":{"type":"\#(type)","message":"\#(message)"}}"#.utf8))
        }
        XCTAssertEqual(problem(401, "authentication_error"), .notSignedIn)
        XCTAssertEqual(problem(400, "invalid_request_error", "Your credit balance is too low to access the Anthropic API."), .limitReached)
        XCTAssertEqual(problem(429, "rate_limit_error"), .busy)
        XCTAssertEqual(problem(529, "overloaded_error"), .busy)
        XCTAssertEqual(problem(403, "permission_error"), .notPermitted)
        XCTAssertEqual(problem(400, "invalid_request_error"), .failed(400))
        XCTAssertEqual(problem(400, "invalid_request_error", "prompt is too long: 1000001 tokens > 1000000 maximum"), .full)
        XCTAssertEqual(ClaudeService.problem(500, Data("<html>".utf8)), .failed(500))
    }

    func testAnErrorInTheStream() async {
        let text = sse(#"{"type":"message_start","message":{}}"#, #"{"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}"#)
        let (_, problem) = await all(ClaudeService(wire: FalseWire([.init(text: text)])) { "key" }.answer(request()))
        XCTAssertEqual(problem, .busy)
    }

    // MARK: ChatGPT

    func testChatGPTStream() async throws {
        let text = sse(#"{"type":"response.created"}"#, #"{"type":"response.output_text.delta","delta":"Hi"}"#,
                       #"{"type":"response.output_item.done","item":{"type":"reasoning","id":"r","encrypted_content":"zz"}}"#,
                       #"{"type":"response.output_item.done","item":{"type":"web_search_call","id":"w","action":{"type":"search","query":"tea"}}}"#,
                       #"{"type":"response.output_item.done","item":{"type":"function_call","id":"f","call_id":"c1","name":"look","namespace":"chinwaggle","arguments":"{\"words\":\"tea\"}"}}"#,
                       #"{"type":"response.completed","response":{}}"#) + "data: [DONE]\n\n"
        let (events, problem) = await all(ChatGPTService(wire: FalseWire([.init(text: text)])) { "token" }.answer(request()))
        XCTAssertNil(problem)
        XCTAssertEqual(events.prefix(2), [.text("Hi"), .webSearch("tea")])
        guard case .ended(.tools, let calls, let replay)? = events.last else { return XCTFail("\(events)") }
        XCTAssertEqual(calls, [.init(id: "c1", name: "look", arguments: ["words": "tea"])])
        XCTAssertEqual(replay.count, 3)
        XCTAssertEqual(replay[0]["encrypted_content"], "zz")
    }

    /// https://developers.openai.com/siwc/token-sharing-open-source/preview-limitations
    func testChatGPTRequestHasNoFieldThatIsRefused() throws {
        let http = try ChatGPTService.http(request([.question("Hello", pictures: [Data([1, 2])]), .replay([["type": "reasoning", "id": "lost"], ["type": "reasoning", "encrypted_content": "zz"]]), .results([.init(callID: "c1", text: "x")])], model: "m", web: true), token: "token")
        XCTAssertEqual(http.value(forHTTPHeaderField: "authorization"), "Bearer token")
        let body = try JSONValue(parsing: http.httpBody!)
        XCTAssertEqual(Set(body.object!.keys), ["model", "instructions", "input", "reasoning", "include", "store", "stream", "tools"])
        XCTAssertEqual(body["include"], ["reasoning.encrypted_content"])
        XCTAssertEqual(body["store"], false)
        XCTAssertEqual(body["tools"]?.array?.map { $0["type"]?.string }, ["namespace", "web_search"])
        XCTAssertEqual(body["input"]?.array?.map { $0["type"]?.string }, ["message", "reasoning", "function_call_output"])
        XCTAssertEqual(body["input"]?.array?[0]["content"]?.array?[1]["image_url"], "data:image/jpeg;base64,AQI=")
    }

    func testChatGPTLimitInTheStream() async {
        let text = sse(#"{"type":"response.output_text.delta","delta":"Half"}"#, #"{"type":"response.failed","response":{"error":{"code":"subscription_sharing_usage_limit_exceeded"}}}"#)
        let (events, problem) = await all(ChatGPTService(wire: FalseWire([.init(text: text)])) { "t" }.answer(request()))
        XCTAssertEqual(events, [.text("Half")])
        XCTAssertEqual(problem, .limitReached)
    }

    func testChatGPTProblems() {
        func problem(_ status: Int, _ code: String) -> AssistantProblem { ChatGPTService.problem(status, Data(#"{"error":{"code":"\#(code)"}}"#.utf8)) }
        XCTAssertEqual(problem(429, "subscription_sharing_usage_limit_exceeded"), .limitReached)
        XCTAssertEqual(problem(503, "subscription_sharing_usage_unavailable"), .busy)
        XCTAssertEqual(problem(403, "subscription_sharing_user_not_eligible"), .notPermitted)
        XCTAssertEqual(ChatGPTService.problem(401, Data(#"{"detail":"x"}"#.utf8)), .notSignedIn)
    }

    func testModels() async throws {
        let wire = FalseWire([.init(text: #"{"models":[{"slug":"a","display_name":"A","visibility":"list"},{"slug":"b","visibility":"hide"}]}"#)])
        let models = try await ChatGPTService(wire: wire) { "t" }.models()
        XCTAssertEqual(models, [.init(id: "a", name: "A")])
    }

    func testNoKeyNoRequest() async {
        let wire = FalseWire([.init(text: "")])
        let (_, problem) = await all(ClaudeService(wire: wire) { throw AssistantProblem.notSignedIn }.answer(request()))
        XCTAssertEqual(problem, .notSignedIn)
        XCTAssertTrue(wire.requests.isEmpty)
    }

    // MARK: JSON

    func testJSONKeepsItsValues() throws {
        let text = #"{"a":[1,2.5,true,null,"x/y"],"b":{"c":-3}}"#
        XCTAssertEqual(try JSONValue(parsing: text).text, text)
    }

    func testSchema() {
        let schema: JSONValue = ["type": "object", "properties": ["n": ["type": "integer"], "k": ["enum": ["a", "b"]], "l": ["type": "array", "items": ["type": "string"]]], "required": ["n"], "additionalProperties": false]
        XCTAssertTrue(JSONSchemaCheck.fits(["n": 1, "k": "a", "l": ["x"]], schema))
        for wrong: JSONValue in [[:], ["n": "1"], ["n": 1, "k": "c"], ["n": 1, "l": [2]], ["n": 1, "z": 1], "n", .null] { XCTAssertFalse(JSONSchemaCheck.fits(wrong, schema), wrong.text) }
    }
}
