import Foundation

/// What the AI can use. The tool runs on this iPhone.
public struct AssistantTool: Sendable {
    /// `looks`: it only reads. `acts`: it can change something, so the person must say yes to each call.
    public enum Kind: Sendable { case looks, acts }
    public var spec: AssistantToolSpec
    public var kind: Kind
    public var run: @Sendable (JSONValue) async throws -> String
    /// Nil: as in the limits.
    public var time: Duration?
    /// Characters of one result. Nil: as in the limits.
    public var most: Int?

    public init(_ spec: AssistantToolSpec, kind: Kind, run: @escaping @Sendable (JSONValue) async throws -> String) { (self.spec, self.kind, self.run) = (spec, kind, run) }
}

public struct AssistantLimits: Sendable {
    /// Requests for one question. The last one is only for the answer.
    public var rounds = 8
    public var tool = Duration.seconds(10)
    /// Without the time that a yes takes. A long written answer about a long meeting needs minutes, and the person can stop it.
    public var question = Duration.seconds(240)
    /// Characters of one result.
    public var result = 12_000
    public init() {}
}

/// Asks the service, runs the tools that it calls, and asks again, until there is an answer.
public struct AssistantLoop: Sendable {
    public enum Step: Equatable, Sendable {
        case text(String)
        case webSearch(String)
        /// The tool begins.
        case calls(AssistantCall)
        /// New steps of the session, to store.
        case add([AssistantItem])
        /// The last one.
        case ended(AssistantEnd)
    }

    private let service: any AssistantService
    private let tools: [AssistantTool]
    private let limits: AssistantLimits
    private let mayGoOn: @Sendable () async -> Bool
    private let asks: @Sendable (AssistantCall) async -> Bool

    /// `mayGoOn`: asked before each request, because the whole history goes out each time. `asks`: the yes of the person for one
    /// call with exactly these arguments.
    public init(service: any AssistantService, tools: [AssistantTool] = [], limits: AssistantLimits = .init(), mayGoOn: @escaping @Sendable () async -> Bool = { true },
                asks: @escaping @Sendable (AssistantCall) async -> Bool = { _ in false }) {
        (self.service, self.tools, self.limits, self.mayGoOn, self.asks) = (service, tools, limits, mayGoOn, asks)
    }

    public func run(_ request: AssistantRequest) -> AsyncThrowingStream<Step, any Error> {
        AsyncThrowingStream { output in
            let work = Task {
                do {
                    try await go(request, output)
                    output.finish()
                } catch { output.finish(throwing: error is CancellationError ? error : error is TooLate ? AssistantProblem.tooSlow : AssistantProblem(error)) }
            }
            output.onTermination = { _ in work.cancel() }
        }
    }

    private func go(_ first: AssistantRequest, _ output: AsyncThrowingStream<Step, any Error>.Continuation) async throws {
        var request = first
        request.tools = tools.map(\.spec)
        let clock = ContinuousClock()
        var end = clock.now + limits.question
        for round in 1...max(1, limits.rounds) {
            try await within(clock.now.duration(to: end)) { try await service.prepare() } result: { _ in }
            guard await mayGoOn() else { throw AssistantProblem.withdrawn }
            var last: (AssistantEnd, [AssistantCall], [JSONValue])?
            let current = request
            try await within(clock.now.duration(to: end)) {
                for try await event in service.answer(current) {
                    switch event {
                    case .text(let text): output.yield(.text(text))
                    case .webSearch(let words): output.yield(.webSearch(words))
                    case .ended(let how, let calls, let replay): return (how, calls, replay)
                    }
                }
                throw AssistantProblem.cut
            } result: { last = $0 }
            guard let (how, calls, replay) = last else { throw AssistantProblem.cut }
            var new: [AssistantItem] = replay.isEmpty ? [] : [.replay(replay)]
            guard how == .tools || how == .goesOn else {
                output.yield(.add(new))
                output.yield(.ended(how))
                return
            }
            if how == .tools {
                var results: [AssistantResult] = []
                for call in calls {
                    if round >= limits.rounds - 1 {
                        results.append(.init(callID: call.id, text: "No more tool calls in this question. Answer now with what you have, and say what you did not read.", isError: true))
                        continue
                    }
                    let (result, waited) = try await answer(call, output)
                    results.append(result)
                    end += waited
                }
                // The results of one round are one step: the services want them together.
                new.append(.results(results))
            }
            output.yield(.add(new))
            request.items += new
        }
        output.yield(.ended(.tooLong))
    }

    private func answer(_ call: AssistantCall, _ output: AsyncThrowingStream<Step, any Error>.Continuation) async throws -> (AssistantResult, waited: Duration) {
        func no(_ text: String) -> AssistantResult { .init(callID: call.id, text: text, isError: true) }
        guard let tool = tools.first(where: { $0.spec.name == call.name }) else { return (no("There is no such tool."), .zero) }
        guard let arguments = call.arguments, JSONSchemaCheck.fits(arguments, tool.spec.schema) else { return (no("The arguments do not fit the schema of the tool. The tool did not run."), .zero) }
        var waited = Duration.zero
        if tool.kind == .acts {
            let clock = ContinuousClock(), start = clock.now
            let isYes = await asks(call)
            waited = start.duration(to: clock.now)
            try Task.checkCancellation()
            guard isYes else { return (no("The person did not say yes. The action was not done. Do not try it again."), waited) }
        }
        output.yield(.calls(call))
        do {
            var text = ""
            try await within(tool.time ?? limits.tool) { try await tool.run(arguments) } result: { text = $0 }
            let most = tool.most ?? limits.result, isLong = text.count > most
            return (.init(callID: call.id, text: isLong ? text.prefix(most) + "\n[The rest was cut off.]" : text), waited)
        } catch let error where !(error is CancellationError) || !Task.isCancelled {
            // An action whose answer is lost can have happened.
            let isLate = error is TooLate
            if tool.kind == .acts { return (no("The answer of the tool is lost. The action may have happened. Tell the person that, and do not try it again."), waited) }
            return (no(isLate ? "The tool did not answer in time." : "The tool did not work."), waited)
        }
    }

    private struct TooLate: Error {}

    private func within<Value: Sendable>(_ time: Duration, _ work: @escaping @Sendable () async throws -> Value, result: (Value) -> Void) async throws {
        let value = try await withThrowingTaskGroup(of: Value.self) { group in
            defer { group.cancelAll() }
            group.addTask(operation: work)
            group.addTask {
                try await Task.sleep(for: max(time, .zero))
                throw TooLate()
            }
            return try await group.next()!
        }
        result(value)
    }
}
