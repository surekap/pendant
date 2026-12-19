import XCTest
@testable import PendantKit

final class ReconnectPolicyTests: XCTestCase {
    func testALostLinkConnectsAgainImmediately() {
        var p = ReconnectPolicy()
        _ = p.handle(.ready)
        XCTAssertEqual(p.handle(.linkLost), .connect(after: 0))
    }

    func testALinkThatNeverBecomesReadyWaitsLongerEachTime() {
        var p = ReconnectPolicy()
        XCTAssertEqual((0..<6).map { _ in p.handle(.linkLost) },
                       [5, 30, 120, 300, 300, 300].map { .connect(after: $0) })
        _ = p.handle(.ready)
        XCTAssertEqual(p.handle(.linkLost), .connect(after: 0))
    }

    func testPairingFailureStopsUntilTheUserStartsAgain() {
        var p = ReconnectPolicy()
        XCTAssertEqual(p.handle(.pairingFailed), .doNothing)
        XCTAssertEqual(p.handle(.linkLost), .doNothing)
        XCTAssertEqual(p.handle(.userStarted), .connect(after: 0))
    }

    func testDisconnectByTheUserStaysDisconnected() {
        var p = ReconnectPolicy()
        _ = p.handle(.ready)
        XCTAssertEqual(p.handle(.userStopped), .doNothing)
        XCTAssertEqual(p.handle(.linkLost), .doNothing)
    }

    func testAFailedConnectionBeforeReadyUsesTheSameDelaysAsALostLink() {
        var p = ReconnectPolicy()
        XCTAssertEqual(p.handle(.connectFailed), .connect(after: 5))
        XCTAssertEqual(p.handle(.linkLost), .connect(after: 30))
        XCTAssertEqual(p.handle(.connectFailed), .connect(after: 120))
    }

    func testAFailedConnectionAfterReadyTriesOnceAtOnceThenBacksOff() {
        var p = ReconnectPolicy()
        _ = p.handle(.ready)
        XCTAssertEqual(p.handle(.connectFailed), .connect(after: 0))
        XCTAssertEqual(p.handle(.connectFailed), .connect(after: 5))
    }

    func testUserStartedResetsTheDelays() {
        var p = ReconnectPolicy()
        _ = p.handle(.linkLost)
        _ = p.handle(.linkLost)
        XCTAssertEqual(p.handle(.userStarted), .connect(after: 0))
        XCTAssertEqual(p.handle(.linkLost), .connect(after: 5))
    }

    func testStoppedStateIsVisibleAndClearedOnlyByTheUser() {
        var p = ReconnectPolicy()
        XCTAssertFalse(p.isStopped)
        _ = p.handle(.userStopped)
        XCTAssertTrue(p.isStopped)
        _ = p.handle(.ready)
        XCTAssertTrue(p.isStopped)
        _ = p.handle(.userStarted)
        XCTAssertFalse(p.isStopped)
        _ = p.handle(.pairingFailed)
        XCTAssertTrue(p.isStopped)
    }

    func testStoppedPolicyDoesNotCountFailures() {
        var p = ReconnectPolicy()
        _ = p.handle(.userStopped)
        XCTAssertEqual(p.handle(.connectFailed), .doNothing)
        XCTAssertEqual(p.handle(.userStarted), .connect(after: 0))
        XCTAssertEqual(p.handle(.linkLost), .connect(after: 5))
    }

    func testADisconnectCallbackWhileWaitingForConnectIsNotALostLink() {
        XCTAssertEqual(ReconnectPolicy.classifyDisconnect(waitingForConnect: true, peripheralIsConnecting: true), .ignore)
        XCTAssertEqual(ReconnectPolicy.classifyDisconnect(waitingForConnect: true, peripheralIsConnecting: false), .connectFailed)
        XCTAssertEqual(ReconnectPolicy.classifyDisconnect(waitingForConnect: false, peripheralIsConnecting: false), .linkLost)
        XCTAssertEqual(ReconnectPolicy.classifyDisconnect(waitingForConnect: false, peripheralIsConnecting: true), .linkLost)
    }
}
