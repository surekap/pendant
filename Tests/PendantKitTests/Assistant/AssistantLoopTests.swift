import Foundation
import Synchronization
import XCTest
@testable import PendantKit

final class AssistantLoopTests: XCTestCase {
    private let ran = Runs()
    private final class Runs: Sendable { let all = Mutex<[JSONValue]>([]); var count: Int { all.withLock { $0.count } } }

    private func tool(_ kind: AssistantTool.Kind, _ run: @escaping @Sendable () async throws -> String = { "result" }) -> AssistantTool {
        AssistantTool(.init(name: "go", description: "", schema: ["type": "object", "properties": ["to": ["type": "string"]], "required": ["to"]]), kind: kind) { [ran] arguments in
            ran.all.withLock { $0.append(arguments) }
            return try await run()
        }
    }

    private let request = AssistantRequest(model: "m", instructions: "", items: [.question("q", pictures: [])])
    private func calls(_ arguments: JSONValue? = ["to": "x"], name: String = "go") -> [AssistantEvent] { [.ended(.tools, calls: [.init(id: "1", name: name, arguments: arguments)], replay: ["r1"])] }
    private let done: [AssistantEvent] = [.text("Yes."), .ended(.answer, calls: [], replay: ["r2"])]

    private func result(_ steps: [AssistantLoop.Step]) -> AssistantResult? {
        for case .add(let items) in steps { for case .results(let results) in items { return results.first } }
        return nil
    }

    func testALookupRunsWithoutAsking() async {
        let service = FalseService([calls(), done])
        let (steps, problem) = await all(AssistantLoop(service: service, tools: [tool(.looks)], asks: { _ in XCTFail("asked"); return false }).run(request))
        XCTAssertNil(problem)
        XCTAssertEqual(steps, [.calls(.init(id: "1", name: "go", arguments: ["to": "x"])), .add([.replay(["r1"]), .results([.init(callID: "1", text: "result")])]), .text("Yes."), .add([.replay(["r2"])]), .ended(.answer)])
        // The second request has the whole history, and only more at the end.
        XCTAssertEqual(service.requests[1].items, request.items + [.replay(["r1"]), .results([.init(callID: "1", text: "result")])])
    }

    func testAnActionNeedsAYes() async {
        for isYes in [true, false] {
            let before = ran.count
            let (steps, _) = await all(AssistantLoop(service: FalseService([calls(), done]), tools: [tool(.acts)], asks: { $0.arguments == ["to": "x"] && isYes }).run(request))
            XCTAssertEqual(ran.count - before, isYes ? 1 : 0)
            XCTAssertEqual(result(steps)?.isError, !isYes)
        }
    }

    func testWithoutSomebodyToAskNoActionRuns() async {
        _ = await all(AssistantLoop(service: FalseService([calls(), done]), tools: [tool(.acts)]).run(request))
        XCTAssertEqual(ran.count, 0)
    }

    func testWrongArgumentsAndUnknownToolsDoNotRun() async {
        for (arguments, name) in [(JSONValue?.none, "go"), (["to": 1], "go"), ([:], "go"), (["to": "x"], "other")] {
            let (steps, _) = await all(AssistantLoop(service: FalseService([calls(arguments, name: name), done]), tools: [tool(.looks)]).run(request))
            XCTAssertEqual(result(steps)?.isError, true)
        }
        XCTAssertEqual(ran.count, 0)
    }

    func testASlowToolDoesNotStopTheAnswer() async {
        var limits = AssistantLimits()
        limits.tool = .milliseconds(30)
        let slow: @Sendable () async throws -> String = { try await Task.sleep(for: .seconds(20)); return "" }
        for kind in [AssistantTool.Kind.looks, .acts] {
            let (steps, problem) = await all(AssistantLoop(service: FalseService([calls(), done]), tools: [tool(kind, slow)], limits: limits, asks: { _ in true }).run(request))
            XCTAssertNil(problem)
            XCTAssertEqual(steps.last, .ended(.answer))
            XCTAssertEqual(result(steps)?.text.contains("may have happened"), kind == .acts)
        }
    }

    func testTheTimeOfAYesDoesNotCount() async {
        var limits = AssistantLimits()
        limits.question = .milliseconds(200)
        let (steps, problem) = await all(AssistantLoop(service: FalseService([calls(), done]), tools: [tool(.acts)], limits: limits, asks: { _ in try? await Task.sleep(for: .milliseconds(400)); return true }).run(request))
        XCTAssertNil(problem)
        XCTAssertEqual(steps.last, .ended(.answer))
    }

    func testTheRoundsHaveAnEnd() async {
        var limits = AssistantLimits()
        limits.rounds = 3
        let service = FalseService(Array(repeating: calls(), count: 9))
        let (steps, _) = await all(AssistantLoop(service: service, tools: [tool(.looks)], limits: limits).run(request))
        XCTAssertEqual(steps.last, .ended(.tooLong))
        XCTAssertEqual(service.requests.count, 3)
        XCTAssertEqual(ran.count, 1)
    }

    /// The last request is for the answer, so the person gets what the AI knows.
    func testTheLastRoundIsForTheAnswer() async {
        var limits = AssistantLimits()
        limits.rounds = 3
        let service = FalseService([calls(), calls(), done])
        let (steps, _) = await all(AssistantLoop(service: service, tools: [tool(.looks)], limits: limits).run(request))
        XCTAssertEqual(steps.last, .ended(.answer))
        XCTAssertTrue("\(service.requests[2].items.last!)".contains("say what you did not read"))
    }

    func testAToolCanHaveItsOwnLength() async {
        var long = tool(.looks) { String(repeating: "x", count: 20_000) }
        for (most, count) in [(nil, 12_024), (20_000, 20_000)] as [(Int?, Int)] {
            long.most = most
            let service = FalseService([calls(), done])
            _ = await all(AssistantLoop(service: service, tools: [long]).run(request))
            guard case .results(let results)? = service.requests[1].items.last else { return XCTFail() }
            XCTAssertEqual(results[0].text.count, count)
        }
    }

    /// A recording became private while the tool ran: its words do not go out again.
    func testNothingGoesOutAfterAWithdrawal() async {
        let service = FalseService([calls(), done])
        let (_, problem) = await all(AssistantLoop(service: service, tools: [tool(.looks)], mayGoOn: { [ran] in ran.count == 0 }).run(request))
        XCTAssertEqual(problem, .withdrawn)
        XCTAssertEqual(service.requests.count, 1)
    }

    func testAPauseOfTheServiceGoesOn() async {
        let service = FalseService([[.text("A"), .ended(.goesOn, calls: [], replay: ["r1"])], done])
        let (steps, _) = await all(AssistantLoop(service: service).run(request))
        XCTAssertEqual(steps.last, .ended(.answer))
        XCTAssertEqual(service.requests[1].items.last, .replay(["r1"]))
    }

    func testALongResultIsCut() async {
        let (steps, _) = await all(AssistantLoop(service: FalseService([calls(), done]), tools: [tool(.looks) { String(repeating: "a", count: 20_000) }]).run(request))
        XCTAssertLessThan(result(steps)!.text.count, 12_100)
    }

    // MARK: Sentences

    func testSentences() {
        var cutter = SentenceCutter(), found: [String] = []
        for character in "The tea costs 3.50 euros. **Buy** it [here](https://a.b/c). No. It is late!\n- One\n- Two" { found += cutter.take(String(character)) }
        found += cutter.end()
        XCTAssertEqual(found, ["The tea costs 3.50 euros.", "Buy it here.", "No. It is late!", "One", "Two"])
    }

    func testALongTextWithoutAnEndIsCutAtASpace() {
        var cutter = SentenceCutter()
        let found = cutter.take(String(repeating: "word ", count: 100))
        XCTAssertEqual(found.count, 2)
        XCTAssertTrue(found.allSatisfy { $0.hasSuffix("word") })
    }

    func testTheTitleOfASession() {
        var session = AssistantSession(provider: .claude, model: "m")
        XCTAssertEqual(session.title, "Question")
        session.turns = [.init(asked: .now, question: "  What\nis this? ", start: .typed)]
        XCTAssertEqual(session.title, "What is this?")
        session.turns[0].question = String(repeating: "a", count: 90)
        XCTAssertEqual(session.title.count, 60)
    }

    /// A new token can take seconds. A mark in this time must count.
    func testTheCheckComesAfterThePreparation() async {
        final class Slow: AssistantService {
            let order = Mutex<[String]>([])
            func prepare() async throws { order.withLock { $0.append("prepare") } }
            func answer(_ request: AssistantRequest) -> AsyncThrowingStream<AssistantEvent, any Error> {
                order.withLock { $0.append("send") }
                return AsyncThrowingStream { $0.yield(.ended(.answer, calls: [], replay: [])); $0.finish() }
            }
        }
        let service = Slow()
        let loop = AssistantLoop(service: service, mayGoOn: { service.order.withLock { $0.append("check") }; return true })
        _ = await all(loop.run(AssistantRequest(model: "m", instructions: "", items: [])))
        XCTAssertEqual(service.order.withLock { $0 }, ["prepare", "check", "send"])
    }
}
