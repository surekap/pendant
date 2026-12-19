import XCTest
@testable import PendantKit

final class MenuActionsTests: XCTestCase {
    func testTheToggleShowsTheRealStateAndTheRightTitle() {
        XCTAssertTrue(LoginItemState.enabled.isOn)
        XCTAssertFalse(LoginItemState.disabled.isOn)
        XCTAssertFalse(LoginItemState.requiresApproval.isOn)
        XCTAssertEqual(LoginItemState.enabled.title, "Start at login")
        XCTAssertEqual(LoginItemState.requiresApproval.title, "Allow in System Settings")
    }

    func testAClickDoesWhatTheStateAllows() {
        XCTAssertEqual(LoginItemState.disabled.action(wantOn: true), .register)
        XCTAssertEqual(LoginItemState.enabled.action(wantOn: false), .unregister)
        XCTAssertEqual(LoginItemState.requiresApproval.action(wantOn: true), .openSystemSettings)
        XCTAssertEqual(LoginItemState.requiresApproval.action(wantOn: false), .unregister)
        XCTAssertEqual(LoginItemState.enabled.action(wantOn: true), .nothing)
        XCTAssertEqual(LoginItemState.disabled.action(wantOn: false), .nothing)
    }

    func testARegisterErrorIsShownAsText() {
        struct Failure: LocalizedError { var errorDescription: String? { "denied" } }
        XCTAssertEqual(LoginItemState.errorText(Failure(), registering: true), "Could not turn on Start at login: denied")
        XCTAssertEqual(LoginItemState.errorText(Failure(), registering: false), "Could not turn off Start at login: denied")
    }

    func testSyncNowWhileTheLoopWaitsForAnOldImportIsRemembered() {
        XCTAssertEqual(SyncNowPolicy.action(isReady: true, phase: .waiting), .wakeNow)
        XCTAssertEqual(SyncNowPolicy.action(isReady: true, phase: .waitingForOldImport), .remember)
        XCTAssertEqual(SyncNowPolicy.action(isReady: true, phase: .syncing), .ignore)
        XCTAssertEqual(SyncNowPolicy.action(isReady: true, phase: nil), .ignore)
        XCTAssertEqual(SyncNowPolicy.action(isReady: false, phase: .waiting), .ignore)
    }

    func testTheMenuItemIsEnabledOnlyWhenConnectedAndIdle() {
        XCTAssertTrue(SyncNowPolicy.isEnabled(isReady: true, isSyncing: false))
        XCTAssertFalse(SyncNowPolicy.isEnabled(isReady: true, isSyncing: true))
        XCTAssertFalse(SyncNowPolicy.isEnabled(isReady: false, isSyncing: false))
    }
}
