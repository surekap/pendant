import XCTest
@testable import PendantKit

/// Apple's engine, as far as `CloudCallback` must protect the app from it: a call from its callback ends the app, and a call
/// that comes meanwhile waits for the end of the callback.
private actor StrictEngine {
    private var isBusy = false
    private(set) var calls = 0

    func callback(_ work: @Sendable () async -> Void) async {
        isBusy = true
        await EngineCallback.$isInside.withValue(true) { await work() }
        isBusy = false
    }

    func send() async {
        EngineCallback.check("a send")
        while isBusy { try? await Task.sleep(for: .milliseconds(2)) }
        calls += 1
    }
}

final class CloudCallbackTests: XCTestCase {
    private func link(_ engine: StrictEngine) -> @Sendable () async -> Void { { await CloudCallback.enter { await engine.send() } } }

    func testTheHandlerNeverHasTheMarksOfTheEngine() async {
        let engine = StrictEngine(), seen = Shared<[Bool]>([])
        await engine.callback {
            await CloudCallback.tell {
                let own = EngineCallback.isInside, task = await Task { EngineCallback.isInside }.value
                seen.value = [own, task]
            }
        }
        XCTAssertEqual(seen.value, [false, false])
    }

    func testAPlainTaskThatAHandlerStartedMayCallAndWaits() async {
        let engine = StrictEngine(), send = link(engine), later = Shared<Task<Int, Never>?>(nil), isOver = Shared(false)
        await engine.callback {
            await CloudCallback.tell {
                later.value = Task {
                    while !isOver.value { try? await Task.sleep(for: .milliseconds(2)) }
                    await send()
                    return await engine.calls
                }
            }
        }
        isOver.value = true
        let calls = await later.value?.value
        XCTAssertEqual(calls, 1, "after the handler, the caller waits for the engine")
    }

    /// The engine waits for the handler. So the call must not wait for the engine.
    func testACallInsideTheHandlerDoesNotWaitForItself() async {
        let engine = StrictEngine(), send = link(engine), done = expectation(description: "the callback ends")
        Task {
            await engine.callback { await CloudCallback.tell { await send() } }
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 5)
        for _ in 0..<500 where await engine.calls == 0 { try? await Task.sleep(for: .milliseconds(2)) }
        let calls = await engine.calls
        XCTAssertEqual(calls, 1, "it is done after the callback")
    }

    func testOutsideACallbackTheCallerWaits() async {
        let engine = StrictEngine()
        await link(engine)()
        let calls = await engine.calls
        XCTAssertEqual(calls, 1)
    }
}
