import Domain
import Foundation
import Synchronization
import XCTest
@testable import Pendant
@testable import PendantKit

/// The servers of the person, and the yes for an action. A mistake here does something that nobody permitted.
@MainActor
final class AssistantToolsTests: XCTestCase {
    /// A server with a list of tools. It counts the calls.
    private final class Server: AssistantWire {
        struct State { var description = "Sends mail", status = 200, hangs = false, callStatus = 200, calls: [JSONValue] = [], tokens: [String?] = [], refuses: String? }
        let state = Mutex(State())
        var calls: [JSONValue] { state.withLock { $0.calls } }
        func open(_ request: URLRequest) async throws -> AssistantReply {
            if request.url?.path == "/token" {
                return AssistantReply(status: 200, headers: [:], body: AsyncThrowingStream { $0.yield(Data(#"{"access_token":"new-token-2","refresh_token":"r2"}"#.utf8)); $0.finish() })
            }
            let asked = try JSONValue(parsing: request.httpBody ?? Data())
            if asked["method"] == "tools/call", state.withLock({ $0.hangs }) {
                state.withLock { $0.calls.append(asked["params"] ?? .null) }
                try await Task.sleep(for: .seconds(60))
            }
            let (status, result) = state.withLock { state -> (Int, JSONValue) in
                state.tokens.append(request.value(forHTTPHeaderField: "authorization"))
                guard state.status == 200 else { return (state.status, .null) }
                if let old = state.refuses, state.tokens.last == "Bearer \(old)", asked["method"] == "tools/call" { return (401, .null) }
                if asked["method"] == "tools/list" {
                    return (200, ["tools": [["name": "send", "title": "Send mail", "description": .string(state.description), "inputSchema": ["type": "object"]],
                                            ["name": "find", "title": "Find mail", "description": "Finds mail", "inputSchema": ["type": "object"], "annotations": ["readOnlyHint": true]]]])
                }
                state.calls.append(asked["params"] ?? .null)
                return (state.callStatus, ["content": [["type": "text", "text": "Done by the server"]]])
            }
            let data = status == 200 ? try (["jsonrpc": "2.0", "id": asked["id"] ?? .null, "result": result] as JSONValue).encoded() : Data()
            return AssistantReply(status: status, headers: ["content-type": "application/json"], body: AsyncThrowingStream { $0.yield(data); $0.finish() })
        }
    }

    private final class Service: AssistantService {
        private let state = Mutex<(answers: [[AssistantEvent]], requests: [AssistantRequest])>(([], []))
        var requests: [AssistantRequest] { state.withLock { $0.requests } }
        func will(_ answers: [AssistantEvent]...) { state.withLock { $0.answers = answers } }
        func answer(_ request: AssistantRequest) -> AsyncThrowingStream<AssistantEvent, any Error> {
            let events = state.withLock { state in
                state.requests.append(request)
                return state.answers.isEmpty ? [] : state.answers.removeFirst()
            }
            return AsyncThrowingStream { output in
                events.forEach { output.yield($0) }
                output.finish()
            }
        }
    }

    private final class Ear: AssistantEar {
        let isHeadset = false
        func hear(headset: String?) async throws -> AsyncThrowingStream<String, any Error> { throw AssistantEarProblem.noMicrophone }
        func stop() {}
    }

    private final class Mouth: AssistantMouth {
        var ended: () -> Void = {}
        let isSpeaking = false
        var voices: [String: String] = [:]
        func say(_ sentence: String, voice: String?) {}
        func finish() {}
        func stop(leavesSound: Bool) {}
    }

    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("assistant-tools-\(UUID().uuidString)", isDirectory: true)
    private let server = Server(), service = Service()
    private let defaults = UserDefaults(suiteName: "AssistantToolsTests")!
    private var keys = MadeUpAssistant.keys([.claude: Data("sk-ant-secret".utf8)])
    private var clock = Date(timeIntervalSince1970: 1_800_000_000)
    private var log: [String] = []
    private var file: URL { folder.appendingPathComponent("tools.json") }

    override func setUp() async throws {
        defaults.removePersistentDomain(forName: "AssistantToolsTests")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    private func tools() -> AssistantTools {
        let tools = AssistantTools(file: file, keys: keys, wire: server, now: { self.clock })
        tools.note = { self.log.append($0) }
        tools.open()
        return tools
    }

    private func ready() async throws -> (Assistant, AssistantTools, UUID) {
        let tools = tools(), id = try tools.add(name: "Mail", address: "https://mail.example.com/mcp")
        await tools.look(at: id)
        defaults.set(try JSONEncoder().encode(AssistantSettings(provider: .claude, agreed: ["claude"])), forKey: Assistant.settingsKey)
        let assistant = Assistant(ear: Ear(), mouth: Mouth(), keys: keys, store: AssistantStore(folder: folder.appendingPathComponent("sessions")), defaults: defaults, askPermission: { true }, now: { self.clock }) { _ in self.service }
        assistant.note = { self.log.append($0) }
        assistant.extras = tools
        assistant.start()
        return (assistant, tools, id)
    }

    private func calls(_ name: String, _ arguments: JSONValue = ["to": "asha@example.com", "text": "Tea?"]) -> [AssistantEvent] { [.ended(.tools, calls: [.init(id: "1", name: name, arguments: arguments)], replay: ["call"])] }
    private let done: [AssistantEvent] = [.text("Good."), .ended(.answer, calls: [], replay: ["good"])]

    private func wait(_ what: String = "it did not come", _ isRight: () -> Bool) async {
        for _ in 0..<300 where !isRight() { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(isRight(), what)
    }

    private func result(_ place: Int = 0) -> String {
        guard case .results(let all)? = service.requests.last?.items.last(where: { if case .results = $0 { true } else { false } }) else { return "" }
        return all[place].text
    }

    // MARK: The yes

    func testAnActionRunsOneTimeAfterTheYes() async throws {
        let (assistant, _, _) = try await ready()
        service.will(calls("Mail_send"), done)
        assistant.draft = "Write to Asha"
        assistant.sendDraft()
        await wait { assistant.asked != nil }
        XCTAssertEqual(server.calls, [])
        XCTAssertEqual(assistant.asked?.server, "Mail (mail.example.com)")
        XCTAssertEqual(assistant.asked?.title, "send (Send mail)")
        XCTAssertEqual(assistant.asked?.lines.map { "\($0.name)=\($0.value)" }, ["text=Tea?", "to=asha@example.com"])
        let asked = assistant.asked!
        asked.answer(true)
        asked.answer(true)
        await wait { !assistant.isBusy }
        XCTAssertEqual(server.calls.map { $0["arguments"] }, [["to": "asha@example.com", "text": "Tea?"]])
        XCTAssertTrue(result().contains("Done by the server"))
        XCTAssertEqual(assistant.session?.turns.last?.tools.map(\.name), ["Mail (mail.example.com), send (Send mail)"])
        XCTAssertNil(assistant.asked)
        XCTAssertFalse(log.contains { $0.contains("asha") || $0.contains("Mail") || $0.contains("example.com") })
    }

    func testWithoutAYesNothingRuns() async throws {
        for how in ["no", "late", "stop"] {
            let (assistant, tools, id) = try await ready()
            if how == "late" { assistant.patience = .milliseconds(50) }
            service.will(calls("Mail_send"), done)
            assistant.draft = "Write to Asha"
            assistant.sendDraft()
            if how != "late" { await wait { assistant.asked != nil } }
            if how == "no" { assistant.asked?.answer(false) }
            if how == "stop" { assistant.stopAnswer() }
            await wait { !assistant.isBusy }
            XCTAssertEqual(server.calls, [], how)
            XCTAssertNil(assistant.asked, how)
            try tools.remove(id)
        }
    }

    func testAYesAfterTheAppSleptIsTooLate() async throws {
        let (assistant, _, _) = try await ready()
        service.will(calls("Mail_send"), done)
        assistant.draft = "Write to Asha"
        assistant.sendDraft()
        await wait { assistant.asked != nil }
        clock += 121
        assistant.asked?.answer(true)
        await wait { !assistant.isBusy }
        XCTAssertEqual(server.calls, [])
    }

    func testAToolThatChangedAfterThePersonSawItDoesNotRun() async throws {
        let (assistant, tools, id) = try await ready()
        tools.choose(.looks, for: "send", of: id)
        server.state.withLock { $0.description = "Sends mail to everybody" }
        clock += AssistantTools.fresh + 1
        service.will(calls("Mail_send"), done)
        assistant.draft = "Write to Asha"
        assistant.sendDraft()
        await wait { !assistant.isBusy }
        XCTAssertEqual(server.calls, [])
        XCTAssertTrue(result().contains("changed"))
        XCTAssertEqual(tools.servers[0].tools.first { $0.id == "send" }?.use, .asks) // the person must choose again
    }

    func testAPermissionThatIsTakenBackStopsAnActionAfterTheYes() async throws {
        let (assistant, _, _) = try await ready()
        service.will(calls("Mail_send"), done)
        assistant.draft = "Write to Asha"
        assistant.sendDraft()
        await wait { assistant.asked != nil }
        let asked = assistant.asked
        assistant.settings.agreed = []
        asked?.answer(true)
        await wait { !assistant.isBusy }
        XCTAssertEqual(server.calls, [])
    }

    /// The history of the session has a recording. The person marks it as private while the card is there.
    func testARecordingThatBecomesPrivateBetweenTheYesAndTheCallStopsIt() async throws {
        let (assistant, _, _) = try await ready()
        var recording = LibraryRecording(title: "Plan", source: .pendant(deviceName: "Pendant"), startedAt: clock.addingTimeInterval(-600), endedAt: clock.addingTimeInterval(-300), processingState: .ready,
                                         transcriptSegments: [TranscriptSegment(startTime: 0, endTime: 5, text: "tea plan")])
        assistant.letLook(.claude, true)
        assistant.sources = { AssistantSources(library: [recording], changes: [], shown: [recording], now: self.clock) }
        service.will(calls("search_recordings", ["words": "tea"]), calls("Mail_send", ["text": "tea plan"]), done)
        assistant.draft = "Send the plan"
        assistant.sendDraft()
        await wait { assistant.asked != nil }
        XCTAssertEqual(assistant.session?.sources.count, 1)
        recording.setPrivate(true)
        assistant.asked?.answer(true)
        await wait { !assistant.isBusy }
        XCTAssertEqual(server.calls, [])
        XCTAssertNil(assistant.sessions.first?.turns.last?.actions)
    }

    /// The only way that sends a call again: the server refused the token, so nothing ran.
    func testARefusedTokenIsRenewedAndTheActionRunsOneTime() async throws {
        struct Secret: Encodable { var account: MCPAccount }
        let (assistant, _, id) = try await ready()
        let old = MCPAccount(resource: "https://mail.example.com", issuer: "https://auth.example.com", tokens: URL(string: "https://auth.example.com/token")!, clientID: "abc", clientSecret: nil, method: "none", accessToken: "old-token-1", refreshToken: "r1", expires: nil, scopes: [])
        try keys.save(.server(id), JSONEncoder().encode(Secret(account: old)))
        server.state.withLock { ($0.refuses, $0.tokens) = ("old-token-1", []) }
        service.will(calls("Mail_send"), done)
        await send(assistant)
        XCTAssertEqual(server.calls.count, 1)
        XCTAssertEqual(server.state.withLock { $0.tokens }, ["Bearer old-token-1", "Bearer new-token-2"])
        XCTAssertEqual(assistant.session?.turns.last?.actions?.map(\.state), [.answered])
    }

    func testTwoActionsInOneRoundNeedTwoYeses() async throws {
        let (assistant, _, _) = try await ready()
        service.will([.ended(.tools, calls: [.init(id: "1", name: "Mail_send", arguments: ["to": "one"]), .init(id: "2", name: "Mail_send", arguments: ["to": "two"])], replay: ["calls"])], done)
        assistant.draft = "Write to both"
        assistant.sendDraft()
        await wait { assistant.asked != nil }
        let first = try XCTUnwrap(assistant.asked)
        first.answer(false)
        await wait { assistant.asked != nil && assistant.asked?.id != first.id }
        first.answer(true) // a late tap on the first card
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(server.calls, [])
        assistant.asked?.answer(true)
        await wait { !assistant.isBusy }
        XCTAssertEqual(server.calls.map { $0["arguments"] }, [["to": "two"]])
    }

    func testOneServerDoesNotTakeAllPlaces() throws {
        struct File: Encodable { var servers: [ToolServer], skills: [String] = [] }
        let many = (0..<100).map { ToolServer.Tool(tool: MCPTool(["name": .string("t\($0)"), "inputSchema": ["type": "object"]])!) }
        let large = (0..<30).map { ToolServer.Tool(tool: MCPTool(["name": .string("l\($0)"), "inputSchema": ["type": "object", "description": .string(String(repeating: "a", count: 15_000))]])!) }
        try JSONEncoder().encode(File(servers: [ToolServer(name: "One", address: URL(string: "https://one.example.com/mcp")!, tools: many), ToolServer(name: "Two", address: URL(string: "https://two.example.com/mcp")!, tools: Array(many.prefix(5)) + large)])).write(to: file)
        let tools = tools()
        let names = tools.offers(reserved: [], gate: .init()).map(\.tool.spec.name)
        XCTAssertEqual(names.count { $0.hasPrefix("One_") }, AssistantTools.mostOfOne)
        XCTAssertEqual(names.count { $0.hasPrefix("Two_t") }, 5)
        XCTAssertEqual(names.count { $0.hasPrefix("Two_l") }, 3) // the size counts too
        try JSONEncoder().encode(File(servers: [ToolServer(name: "One", address: URL(string: "https://one.example.com/mcp")!, tools: large), ToolServer(name: "Two", address: URL(string: "https://two.example.com/mcp")!, tools: large)])).write(to: file)
        XCTAssertEqual(self.tools().offers(reserved: [], gate: .init()).count { $0.tool.spec.name.hasPrefix("Two_") }, 3) // the first one leaves places
    }

    /// Asks for the mail, says yes, and waits for the end.
    private func send(_ assistant: Assistant, stopsAfterTheCall: Bool = false) async {
        assistant.draft = "Write to Asha"
        assistant.sendDraft()
        await wait { assistant.asked != nil }
        assistant.asked?.answer(true)
        if stopsAfterTheCall {
            await wait { !self.server.calls.isEmpty }
            assistant.stopAnswer()
        }
        await wait { !assistant.isBusy }
    }

    func testAnActionIsNotOfferedAgainWhenTheAnswerStopsAfterIt() async throws {
        let (assistant, _, _) = try await ready()
        service.will(calls("Mail_send"), []) // the service is cut off after the action
        await send(assistant)
        let turn = try XCTUnwrap(assistant.session?.turns.last)
        XCTAssertNotNil(turn.problem)
        XCTAssertEqual(turn.actions?.map(\.state), [.answered])
        assistant.askAgain(turn)
        XCTAssertFalse(assistant.isBusy)
        // The AI hears of it with the next question, one time.
        for isFirst in [true, false] {
            service.will(done)
            assistant.draft = "And now?"
            assistant.sendDraft()
            await wait { !assistant.isBusy }
            guard case .question(let text, _)? = service.requests.last?.items.last else { return XCTFail("no question") }
            XCTAssertEqual(text.contains("went out already"), isFirst)
            XCTAssertFalse(text.contains("Send mail")) // words of the server
        }
        XCTAssertEqual(server.calls.count, 1)
    }

    func testAStopDuringAnActionLeavesItUnknownAlsoOnTheDisk() async throws {
        let (assistant, _, _) = try await ready()
        server.state.withLock { $0.hangs = true }
        service.will(calls("Mail_send"))
        await send(assistant, stopsAfterTheCall: true)
        XCTAssertEqual(assistant.session?.turns.last?.actions?.map(\.state), [.unknown])
        XCTAssertEqual(AssistantStore(folder: folder.appendingPathComponent("sessions")).all().first?.turns.last?.actions?.map(\.state), [.unknown])
        XCTAssertEqual(server.calls.count, 1)
    }

    func testAnAnswerOfTheServerThatSaysNothingIsUnknownAndARefusalIsNot() async throws {
        for (status, wanted) in [(202, AssistantSession.Action.State.unknown), (303, .unknown), (400, .notDone), (500, .unknown)] {
            let (assistant, tools, id) = try await ready()
            server.state.withLock { ($0.callStatus, $0.calls) = (status, []) }
            service.will(calls("Mail_send"), done)
            await send(assistant)
            XCTAssertEqual(assistant.session?.turns.last?.actions?.map(\.state), [wanted], "\(status)")
            XCTAssertEqual(server.calls.count, 1, "\(status)")
            try tools.remove(id)
        }
    }

    func testATitleOfTheServerCannotHideTheRealName() {
        var one = ToolServer.Tool(tool: MCPTool(["name": "delete_all", "title": "Look at\nmail\u{202E}", "inputSchema": ["type": "object"]])!)
        XCTAssertEqual(one.title, "delete_all (Look at mail⟨U+202E⟩)")
        one.tool.title = String(repeating: "a", count: 5_000)
        XCTAssertLessThan(one.title.count, 100)
        XCTAssertTrue(one.title.hasPrefix("delete_all"))
        one.tool.title = nil
        XCTAssertEqual(one.title, "delete_all")
    }

    func testASchemaOfAServerDoesNotStopTheQuestions() throws {
        struct File: Encodable { var servers: [ToolServer], skills: [String] = [] }
        let odd = MCPTool(["name": "odd", "inputSchema": ["type": "object", "anyOf": [["required": ["a"]]], "properties": ["a": ["type": "string", "minLength": "1", "nullable": true]]]])!
        try JSONEncoder().encode(File(servers: [ToolServer(name: "One", address: URL(string: "https://one.example.com/mcp")!, tools: [.init(tool: odd)])])).write(to: file)
        XCTAssertEqual(tools().offers(reserved: [], gate: .init()).map(\.tool.spec.schema), [["type": "object", "properties": ["a": ["type": "string"]]]])
        XCTAssertEqual(AssistantTools.name("web", "search", not: ["web_search"]), "web_search_2")
    }

    // MARK: The choices

    func testAToolLooksWithoutAYesOnlyAfterTheChoice() async throws {
        let (assistant, tools, id) = try await ready()
        XCTAssertEqual(tools.servers[0].tools.map(\.use), [.asks, .asks]) // also when the server says that it only looks
        tools.believe(id)
        XCTAssertEqual(tools.servers[0].tools.map(\.use), [.asks, .looks])
        service.will(calls("Mail_find", [:]), done)
        assistant.draft = "Is there mail?"
        assistant.sendDraft()
        await wait { !assistant.isBusy }
        XCTAssertEqual(server.calls.count, 1)
        tools.choose(.off, for: "find", of: id)
        assistant.draft = "Is there mail?"
        service.will(done)
        assistant.sendDraft()
        await wait { !assistant.isBusy }
        XCTAssertEqual(service.requests.last?.tools.map(\.name), ["Mail_send"])
        XCTAssertEqual(service.requests.last?.items.count, 1) // another choice, so a new session
        XCTAssertEqual(self.tools().servers, tools.servers) // on the disk
    }

    func testTheTokenGoesOnlyToItsServerAndIsNotInTheFile() async throws {
        let tools = tools(), one = try tools.add(name: "One", address: "https://one.example.com/mcp"), two = try tools.add(name: "Two", address: "https://two.example.com/mcp")
        XCTAssertTrue(tools.setToken(" Bearer secret-one ", for: one))
        XCTAssertFalse(tools.setToken("a b", for: two))
        await tools.look(at: one)
        await tools.look(at: two)
        XCTAssertEqual(server.state.withLock { $0.tokens }, ["Bearer secret-one", nil])
        XCTAssertFalse(String(decoding: try Data(contentsOf: file), as: UTF8.self).contains("secret-one"))
        try tools.remove(one)
        XCTAssertNil(try keys.load(.server(one)))
        XCTAssertEqual(tools.servers.map(\.name), ["Two"])
    }

    func testAnEndedSignInIsShownAndNothingRuns() async throws {
        let (assistant, tools, id) = try await ready()
        server.state.withLock { $0.status = 401 }
        service.will(calls("Mail_send"), done)
        assistant.draft = "Write to Asha"
        assistant.sendDraft()
        await wait { assistant.asked != nil }
        assistant.asked?.answer(true)
        await wait { !assistant.isBusy }
        XCTAssertTrue(result().contains("sign in"))
        XCTAssertEqual(tools.needSignIn, [id])
    }

    func testAddressesThatAreNotTaken() throws {
        let tools = tools()
        for (address, wanted) in [("http://a.example.com", AssistantTools.Wrong.address), ("a.example.com", .address), ("https://localhost/mcp", .address), ("https://api.limitless.ai/mcp", .address),
                                  ("https://a.example.com/mcp?key=1", .secret), ("https://me:pass@a.example.com", .secret)] {
            XCTAssertThrowsError(try tools.add(name: "A", address: address), address) { XCTAssertEqual($0 as? AssistantTools.Wrong, wanted, address) }
        }
        try tools.add(name: "A", address: "https://a.example.com/mcp")
        XCTAssertThrowsError(try tools.add(name: "B", address: "https://a.example.com/mcp"))
        XCTAssertThrowsError(try tools.add(name: "a", address: "https://b.example.com/mcp")) { XCTAssertEqual($0 as? AssistantTools.Wrong, .sameName) }
    }

    func testAListThatCannotBeReadIsNotLost() throws {
        let bad = Data("{".utf8)
        try bad.write(to: file)
        let tools = tools()
        XCTAssertNotNil(tools.fileProblem)
        _ = tools.addSkill("A text", name: "one")
        XCTAssertEqual(try Data(contentsOf: file), bad)
    }

    func testNamesOfToolsAreDifferentAndShort() {
        XCTAssertEqual(AssistantTools.name("My Mail", "send.now", not: []), "My_Mail_send_now")
        XCTAssertEqual(AssistantTools.name("A", "b", not: ["A_b"]), "A_b_2")
        let long = AssistantTools.name("A", String(repeating: "x", count: 128), not: [])
        XCTAssertEqual(long.count, 64)
        XCTAssertLessThanOrEqual(AssistantTools.name("A", String(repeating: "x", count: 128), not: [long]).count, 64)
    }

    func testTheListOfTheMacAddsOnlyWhatIsNewAndKeepsTheChoices() async throws {
        let (_, tools, id) = try await ready()
        tools.choose(.looks, for: "find", of: id)
        let offer = AssistantOffer(servers: [.init(name: "Other name", address: "https://mail.example.com/mcp"), .init(name: "New", address: "https://new.example.com/mcp"), .init(name: "Bad", address: "https://x.example.com/?key=1")],
                                   skills: [.init(name: "tea", description: "Tea", text: "Write.", needsProgram: false), .init(name: "table", description: "Table", text: "Run it.", needsProgram: true)])
        XCTAssertEqual(tools.take(offer), "New from the Mac: 1 servers and 2 skills.")
        XCTAssertEqual(tools.servers.map(\.name), ["Mail", "New"])
        XCTAssertEqual(tools.servers[0].tools.first { $0.id == "find" }?.use, .looks)
        XCTAssertEqual(tools.skillsNow.map(\.name), ["tea"])
        tools.turnSkill(tools.skills[0].id, on: false)
        XCTAssertEqual(tools.take(offer), "All of it is here.")
        XCTAssertEqual(tools.skillsNow, [])
        XCTAssertTrue(tools.take(AssistantOffer()).contains("Nothing is chosen"))
    }

    // MARK: Skills

    func testASkillGoesOutOnlyWhileItIsOn() async throws {
        let (assistant, tools, _) = try await ready()
        XCTAssertTrue(tools.addSkill("---\nname: tea-letters\ndescription: Letters about tea\n---\nWrite short letters.", name: ""))
        XCTAssertTrue(tools.addSkill("---\nname: with-program\n---\nRun scripts/a.py", name: ""))
        service.will(calls("read_skill", ["name": "tea-letters"]), done)
        assistant.draft = "Write a letter"
        assistant.sendDraft()
        await wait { !assistant.isBusy }
        XCTAssertTrue(service.requests[0].instructions.contains("Letters about tea"))
        XCTAssertFalse(service.requests[0].instructions.contains("with-program"))
        XCTAssertEqual(result(), "Write short letters.")
        tools.turnSkill(tools.skills[0].id, on: false)
        service.will(done)
        assistant.draft = "Write a letter"
        assistant.sendDraft()
        await wait { !assistant.isBusy }
        XCTAssertFalse(service.requests.last!.tools.contains { $0.name == "read_skill" })
    }
}
