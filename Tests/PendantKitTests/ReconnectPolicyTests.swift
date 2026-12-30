import CoreBluetooth
import XCTest
@testable import PendantKit

final class ReconnectPolicyTests: XCTestCase {
    func testManualPairingRetryStopsAfterOneFailureAndCannotOverrideUserStop() {
        var policy = ReconnectPolicy()
        _ = policy.handle(.userStopped)
        XCTAssertFalse(policy.tryOnce())
        _ = policy.handle(.userStarted)
        _ = policy.handle(.pairingFailed)
        XCTAssertTrue(policy.tryOnce())
        XCTAssertFalse(policy.tryOnce())
        XCTAssertEqual(policy.handle(.connectFailed), .doNothing)
        XCTAssertTrue(policy.stoppedBecauseOfPairing)
        XCTAssertEqual(policy.handle(.linkLost), .doNothing)
        XCTAssertTrue(policy.tryOnce())
        _ = policy.handle(.ready)
        XCTAssertFalse(policy.tryingOnce)
        XCTAssertEqual(policy.handle(.linkLost), .connect(after: 0))
    }

    private typealias Action = ReconnectPolicy.Action

    func testALinkThatFailsRightAfterReadyAgainAndAgainBacksOff() {
        var p = ReconnectPolicy()
        var delays: [Action] = []
        for _ in 0..<5 {
            _ = p.handle(.ready)
            delays.append(p.handle(.linkLost))
        }
        // The first loss may retry at once. A link that keeps failing straight after `ready` must then wait.
        XCTAssertEqual(delays, [0, 5, 30, 120, 300].map { .connect(after: $0) })
    }

    func testTheDelayResetsOnlyAfterTheLinkStayedReady() {
        var p = ReconnectPolicy()
        _ = p.handle(.ready)
        _ = p.handle(.linkLost)
        _ = p.handle(.ready)
        XCTAssertEqual(p.handle(.linkLost), .connect(after: 5))
        _ = p.handle(.ready)
        _ = p.handle(.readyStable)
        XCTAssertEqual(p.handle(.linkLost), .connect(after: 0))
        _ = p.handle(.ready)
        XCTAssertEqual(p.handle(.linkLost), .connect(after: 5))
    }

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
        _ = p.handle(.readyStable)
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

    // MARK: Pairing errors

    func testTheClassifierSeparatesBrokenSuspectAndOrdinaryErrors() {
        XCTAssertEqual(ReconnectPolicy.classifyPairingError(CBError(.peerRemovedPairingInformation)), .broken)
        XCTAssertEqual(ReconnectPolicy.classifyPairingError(CBError(.tooManyLEPairedDevices)), .broken)
        XCTAssertEqual(ReconnectPolicy.classifyPairingError(CBError(.encryptionTimedOut)), .suspect)
        XCTAssertEqual(ReconnectPolicy.classifyPairingError(CBATTError(.insufficientEncryption)), .suspect)
        XCTAssertEqual(ReconnectPolicy.classifyPairingError(CBATTError(.insufficientAuthentication)), .suspect)
        XCTAssertEqual(ReconnectPolicy.classifyPairingError(CBError(.connectionTimeout)), .none)
        XCTAssertEqual(ReconnectPolicy.classifyPairingError(CBATTError(.invalidHandle)), .none)
        XCTAssertEqual(ReconnectPolicy.classifyPairingError(NSError(domain: "x", code: 1)), .none)
        XCTAssertEqual(ReconnectPolicy.classifyPairingError(nil), .none)
    }

    func testTheThirdSuspectStopsAsAPairingFailure() {
        var p = ReconnectPolicy()
        XCTAssertEqual(p.handle(.pairingSuspect), .connect(after: 5))
        XCTAssertEqual(p.handle(.pairingSuspect), .connect(after: 30))
        XCTAssertFalse(p.isStopped)
        XCTAssertEqual(p.handle(.pairingSuspect), .doNothing)
        XCTAssertTrue(p.isStopped)
        XCTAssertTrue(p.stoppedBecauseOfPairing)
        XCTAssertEqual(p.handle(.linkLost), .doNothing)
    }

    func testReadyClearsTheSuspectCount() {
        var p = ReconnectPolicy()
        _ = p.handle(.pairingSuspect)
        _ = p.handle(.pairingSuspect)
        _ = p.handle(.ready)
        _ = p.handle(.pairingSuspect)
        _ = p.handle(.pairingSuspect)
        XCTAssertFalse(p.isStopped)
    }

    func testUserStartedClearsTheSuspectCountAndThePairingStop() {
        var p = ReconnectPolicy()
        _ = p.handle(.pairingSuspect)
        _ = p.handle(.pairingSuspect)
        _ = p.handle(.userStarted)
        _ = p.handle(.pairingSuspect)
        _ = p.handle(.pairingSuspect)
        XCTAssertFalse(p.isStopped)
        _ = p.handle(.pairingSuspect)
        XCTAssertTrue(p.stoppedBecauseOfPairing)
        _ = p.handle(.userStarted)
        XCTAssertFalse(p.isStopped)
        XCTAssertFalse(p.stoppedBecauseOfPairing)
    }

    func testPlainDropsBetweenSuspectsNeitherCountNorClear() {
        var p = ReconnectPolicy()
        _ = p.handle(.pairingSuspect)
        _ = p.handle(.linkLost)
        _ = p.handle(.connectFailed)
        _ = p.handle(.pairingSuspect)
        _ = p.handle(.linkLost)
        XCTAssertFalse(p.isStopped)
        XCTAssertEqual(p.handle(.pairingSuspect), .doNothing)
        XCTAssertTrue(p.stoppedBecauseOfPairing)
    }

    func testADropAfterAnEncryptionErrorInTheSameAttemptCounts() {
        var p = ReconnectPolicy()
        for _ in 0..<2 {
            _ = p.handle(.encryptionErrorSeen)
            _ = p.handle(.linkLost)
        }
        XCTAssertFalse(p.isStopped)
        _ = p.handle(.encryptionErrorSeen)
        XCTAssertEqual(p.handle(.connectFailed), .doNothing)
        XCTAssertTrue(p.stoppedBecauseOfPairing)
    }

    func testAPlainDropAfterACountedDropDoesNotCountAgain() {
        var p = ReconnectPolicy()
        _ = p.handle(.encryptionErrorSeen)
        _ = p.handle(.linkLost)
        for _ in 0..<5 { _ = p.handle(.linkLost) }
        XCTAssertFalse(p.isStopped)
    }

    func testAPairingFailureIsAPairingStop() {
        var p = ReconnectPolicy()
        _ = p.handle(.pairingFailed)
        XCTAssertTrue(p.stoppedBecauseOfPairing)
        var q = ReconnectPolicy()
        _ = q.handle(.userStopped)
        XCTAssertFalse(q.stoppedBecauseOfPairing)
    }
}
