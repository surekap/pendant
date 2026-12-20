import CoreBluetooth
import Foundation
import XCTest
@testable import PendantKit

final class ConnectionPlanTests: XCTestCase {
    private let mac = ConnectionPlan(system: .mac)
    private let phone = ConnectionPlan(system: .phone)
    private let pendant = UUID(), other = UUID()

    // MARK: The next step without a click

    func testAKnownPendantIsConnectedOnBothSystems() {
        for plan in [mac, phone] {
            XCTAssertEqual(plan.automaticStep(remembered: true, known: true, stopped: false), .connect)
        }
    }

    func testThePhoneNeverScans() {
        XCTAssertEqual(mac.automaticStep(remembered: true, known: false, stopped: false), .scan)
        XCTAssertEqual(mac.automaticStep(remembered: false, known: false, stopped: false), .nothing)
        XCTAssertEqual(phone.automaticStep(remembered: true, known: false, stopped: false), .askToAdd(again: true))
        XCTAssertEqual(phone.automaticStep(remembered: false, known: false, stopped: false), .askToAdd(again: false))
    }

    func testNothingHappensAfterAStop() {
        for plan in [mac, phone] {
            for known in [true, false] {
                XCTAssertEqual(plan.automaticStep(remembered: true, known: known, stopped: true), .nothing)
            }
        }
    }

    // MARK: Waits

    func testTheMacWaitsWithATimerAndThePhoneLetsTheSystemWait() {
        XCTAssertEqual(mac.retry(after: 0), .request(startDelay: nil))
        XCTAssertEqual(mac.retry(after: 30), .timer(30))
        XCTAssertEqual(phone.retry(after: 0), .request(startDelay: nil))
        XCTAssertEqual(phone.retry(after: 30), .request(startDelay: 30))
    }

    func testThePhoneOpensARequestAfterEveryLossUntilAStop() {
        var policy = ReconnectPolicy()
        for _ in 0..<10 {
            guard case .connect(let delay) = policy.handle(.linkLost) else { return XCTFail("no new connection") }
            guard case .request = phone.retry(after: delay) else { return XCTFail("a timer does not run while suspended") }
        }
        _ = policy.handle(.userStopped)
        XCTAssertEqual(policy.handle(.linkLost), .doNothing)
    }

    func testADelayedRequestThatFailsTooEarlyIsARefusalWhateverTheErrorIs() {
        for error in [CBError(.invalidParameters), CBError(.connectionLimitReached), CBError(.unknown), CocoaError(.fileNoSuchFile), nil] as [Error?] {
            var plan = phone
            plan.requestEnded(.failed(error), delay: 5, after: .milliseconds(20))
            XCTAssertEqual(plan.retry(after: 30), .pause(ConnectionPlan.shortestPause), "\(String(describing: error))")
        }
    }

    func testAFailureAfterTheDelayIsNoRefusal() {
        var plan = phone
        plan.requestEnded(.failed(nil), delay: 5, after: .seconds(6))
        plan.requestEnded(.failed(nil), delay: nil, after: .milliseconds(20)) // had no delay to refuse
        XCTAssertEqual(plan.retry(after: 30), .request(startDelay: 30))
    }

    func testALateDisconnectOfTheOldLinkIsNoRefusalButASecondOneIs() {
        var plan = phone
        plan.requestEnded(.disconnected, delay: 5, after: .milliseconds(20))
        XCTAssertEqual(plan.retry(after: 30), .request(startDelay: 30))
        plan.linkOpened()
        plan.requestEnded(.disconnected, delay: 5, after: .milliseconds(20))
        XCTAssertEqual(plan.retry(after: 30), .request(startDelay: 30))
        plan.requestEnded(.disconnected, delay: 30, after: .milliseconds(20))
        XCTAssertEqual(plan.retry(after: 120), .pause(ConnectionPlan.shortestPause))
    }

    func testRequestsThatAlwaysFailAtOnceNeverRunWithoutAWait() {
        var policy = ReconnectPolicy(), plan = phone, delay: TimeInterval?, waits = 0
        _ = policy.handle(.ready)
        for _ in 0..<50 {
            plan.requestEnded(.failed(CBError(.connectionLimitReached)), delay: delay, after: .milliseconds(5))
            guard case .connect(let after) = policy.handle(.connectFailed) else { return XCTFail("no new request") }
            switch plan.retry(after: after) {
            case .request(let startDelay): delay = startDelay
            case .pause: (delay, waits) = (nil, waits + 1)
            case .timer: XCTFail("a timer alone does not run while suspended")
            }
        }
        // At most one request at once after the link, and one with a delay that is refused.
        XCTAssertGreaterThanOrEqual(waits, 48)
    }

    func testAReadyLinkLetsTheSystemWaitAgain() {
        var plan = phone
        plan.requestEnded(.failed(nil), delay: 5, after: .zero)
        plan.becameReady()
        XCTAssertEqual(plan.retry(after: 5), .request(startDelay: 5))
    }

    func testNothingOfThisChangesTheMac() {
        var plan = mac
        plan.requestEnded(.failed(CBError(.invalidParameters)), delay: 5, after: .zero)
        XCTAssertEqual(plan.retry(after: 30), .timer(30))
        XCTAssertFalse(plan.isStalled(openFor: .seconds(3600)))
    }

    func testOnlyThePhoneStartsAnOldAttemptAgain() {
        XCTAssertTrue(phone.isStalled(openFor: ReconnectPolicy.readyTimeLimit))
        XCTAssertFalse(phone.isStalled(openFor: .seconds(119)))
        XCTAssertFalse(phone.isStalled(openFor: nil))
    }

    func testALinkThatJustOpenedIsNotDropped() {
        // iOS woke the app because the Pendant connected, and the app asks to reconnect before it was told about the link.
        for delayed in [true, false] { XCTAssertTrue(phone.keepsRequest(link: .connected, delayed: delayed)) }
    }

    func testAnOpenRequestWithoutADelayIsKept() {
        XCTAssertTrue(phone.keepsRequest(link: .connecting, delayed: false))
        XCTAssertFalse(phone.keepsRequest(link: .connecting, delayed: true)) // the app is open now: do not wait
        for delayed in [true, false] { XCTAssertFalse(phone.keepsRequest(link: .disconnected, delayed: delayed)) }
    }

    func testTheMacMakesItsRequestAgainAfterASleep() {
        for link in [ConnectionPlan.Link.connected, .connecting, .disconnected] {
            for delayed in [true, false] { XCTAssertFalse(mac.keepsRequest(link: link, delayed: delayed)) }
        }
    }

    func testOnlyAnUnknownStateKeepsWhatWasRestored() {
        XCTAssertTrue(ConnectionPlan.keepsRestored(in: .unknown))
        for state in [CBManagerState.resetting, .poweredOff, .unauthorized, .unsupported, .poweredOn] {
            XCTAssertFalse(ConnectionPlan.keepsRestored(in: state))
        }
    }

    func testTheTimeLimitCountsOnlyTimeInWhichThePhoneAppRuns() {
        // A step that ends late, because the app was suspended, counts as one step.
        XCTAssertEqual(mac.readyLimit.steps, 1)
        XCTAssertGreaterThan(phone.readyLimit.steps, 1)
        for plan in [mac, phone] {
            XCTAssertEqual(plan.readyLimit.each * plan.readyLimit.steps, ReconnectPolicy.readyTimeLimit)
        }
    }

    func testOnlyThePhoneJudgesAStableLinkByTheClockWhenItIsLost() {
        XCTAssertTrue(phone.wasStable(readyFor: ReconnectPolicy.stableReadyTime))
        XCTAssertFalse(phone.wasStable(readyFor: .seconds(29)))
        XCTAssertFalse(phone.wasStable(readyFor: nil))
        XCTAssertFalse(mac.wasStable(readyFor: .seconds(3600))) // its timer has already said so
    }

    // MARK: Restored peripherals

    func testARestoredPendantContinuesFromItsState() {
        func step(_ link: ConnectionPlan.Link) -> ConnectionPlan.Restored {
            ConnectionPlan.restored(id: pendant, link: link, remembered: pendant)
        }
        XCTAssertEqual(step(.connected), .findServices)
        XCTAssertEqual(step(.connecting), .request)
        XCTAssertEqual(step(.disconnected), .request)
    }

    func testAnyOtherRestoredPeripheralIsLetGo() {
        for link in [ConnectionPlan.Link.connected, .connecting, .disconnected] {
            XCTAssertEqual(ConnectionPlan.restored(id: other, link: link, remembered: pendant), .letGo)
            XCTAssertEqual(ConnectionPlan.restored(id: other, link: link, remembered: nil), .letGo)
        }
    }

    // MARK: A Pendant from the accessory picker

    func testAdoptStartsBluetoothWhenItIsOff() {
        XCTAssertEqual(ConnectionPlan.adopt(pendant, linkedTo: nil, enabled: false, poweredOn: false), .startBluetooth)
    }

    func testAdoptBeforeBluetoothIsReadyWaits() {
        XCTAssertEqual(ConnectionPlan.adopt(pendant, linkedTo: nil, enabled: true, poweredOn: false), .waitForBluetooth)
    }

    func testAdoptOfTheSamePendantKeepsItsLink() {
        XCTAssertEqual(ConnectionPlan.adopt(pendant, linkedTo: pendant, enabled: true, poweredOn: true), .keepLink)
    }

    func testAdoptOfTheSamePendantEndsALongWait() {
        XCTAssertEqual(ConnectionPlan.adopt(pendant, linkedTo: pendant, delayed: true, enabled: true, poweredOn: true), .connect(droppingOldLink: true))
    }

    func testAdoptOfAnotherPendantDropsTheOldLinkFirst() {
        XCTAssertEqual(ConnectionPlan.adopt(pendant, linkedTo: other, enabled: true, poweredOn: true), .connect(droppingOldLink: true))
        XCTAssertEqual(ConnectionPlan.adopt(pendant, linkedTo: nil, enabled: true, poweredOn: true), .connect(droppingOldLink: false))
    }
}
