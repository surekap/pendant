import XCTest
@testable import PendantKit

final class ExclusiveActionTests: XCTestCase {
    func testOnlyOneActionRuns() throws {
        var action = ExclusiveAction()
        XCTAssertFalse(action.isRunning)
        let first = try XCTUnwrap(action.begin())
        XCTAssertTrue(action.isRunning)
        XCTAssertNil(action.begin())
        action.end(first)
        XCTAssertFalse(action.isRunning)
    }

    func testAnActionThatEndsAgainDoesNotEndTheNextOne() throws {
        var action = ExclusiveAction()
        let first = try XCTUnwrap(action.begin())
        action.end(first) // it lets go, and waits for the transcriptions
        let second = try XCTUnwrap(action.begin())
        action.end(first) // now it returns
        XCTAssertTrue(action.isRunning)
        XCTAssertNil(action.begin())
        action.end(second)
        XCTAssertFalse(action.isRunning)
    }
}
