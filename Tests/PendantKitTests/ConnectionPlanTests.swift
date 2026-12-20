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
        XCTAssertEqual(phone.automaticStep(remembered: true, known: false, stopped: false), .askToAdd)
        XCTAssertEqual(phone.automaticStep(remembered: false, known: false, stopped: false), .askToAdd)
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

    func testAPhoneThatRefusesTheDelayStillGetsARequest() {
        var plan = phone
        plan.systemDelayRefused = true
        XCTAssertEqual(plan.retry(after: 300), .request(startDelay: nil))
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
