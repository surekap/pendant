import Foundation
import XCTest
@testable import PendantKit

final class LivePageWindowTests: XCTestCase {
    private func record(_ index: Int, device: String = "mac") -> PendantPageRecord {
        let id = PendantPageIdentity(deviceID: device, sessionID: "1", runID: "1", sequence: index, pageIndex: index)
        return PendantPageRecord(identity: id, rawPageHash: "fixture", receivedAt: Date(), state: .received, verification: .pending)
    }

    func testExactRangeRequiresContinuousSameConnectionReceipt() {
        var window = LivePageWindow()
        window.append(record(10))
        window.append(record(12))
        XCTAssertFalse(window.covers(10...12, device: "mac"))
        window.append(record(11))
        XCTAssertFalse(window.covers(10...12, device: "mac"))
        window.append(record(12))
        XCTAssertTrue(window.covers(11...12, device: "mac"))
        XCTAssertFalse(window.covers(10...11, device: "mac"))
        XCTAssertFalse(window.covers(11...12, device: "other"))
        window.append(record(13, device: "other"))
        XCTAssertFalse(window.covers(11...13, device: "mac"))
        window.reset()
        XCTAssertFalse(window.covers(13...13, device: "other"))
    }

    func testOneExtraReportedIndexIsNeverIncludedInCleanup() throws {
        var window = LivePageWindow()
        for i in 26541...26942 { window.append(record(i)) }
        let status = PendantDeviceStatus(totalPages: 4000, freePages: 3598,
                                         oldestFlashPage: 26541, newestFlashPage: 26943)
        let plan = try XCTUnwrap(window.plan(status: status, device: "mac", cleanupEnabled: true))
        XCTAssertEqual(plan.outstanding, 26943)
        XCTAssertEqual(plan.acknowledgement.ackIndex, 26942)
        XCTAssertEqual(plan.acknowledgement.storedCount, 402)
        XCTAssertEqual(plan.acknowledgement.freeing(within: plan.coverage(of: window.records)), .free(through: 26942, pages: 402))
        XCTAssertNil(window.plan(status: status, device: "mac", cleanupEnabled: false))
        XCTAssertNil(window.plan(status: status, device: "other", cleanupEnabled: true))

        // A new receipt during verification invalidates the old plan.
        window.append(record(26943))
        XCTAssertNil(window.plan(status: status, device: "mac", cleanupEnabled: true))
        let updated = PendantDeviceStatus(totalPages: 4000, freePages: 3597,
                                          oldestFlashPage: 26541, newestFlashPage: 26943)
        let complete = try XCTUnwrap(window.plan(status: updated, device: "mac", cleanupEnabled: false))
        XCTAssertNil(complete.outstanding)
        XCTAssertEqual(complete.verified.count, 403)
    }

    func testFreedPagesLeaveTheWindow() {
        var window = LivePageWindow()
        for i in 10...14 { window.append(record(i)) }
        let generation = window.generation
        window.drop(through: 12)
        XCTAssertTrue(window.covers(13...14, device: "mac"))
        XCTAssertNotEqual(window.generation, generation)
        window.drop(through: 20)
        XCTAssertTrue(window.records.isEmpty)
    }

    func testThePlanFreesOnlyWhatTheVerifiedRecordsCover() {
        let plan = LivePagePlan(verified: 10...14, outstanding: 15)
        XCTAssertEqual(plan.acknowledgement.freeing(within: plan.coverage(of: (10...14).map { record($0) })), .free(through: 14, pages: 5))
        XCTAssertEqual(plan.acknowledgement.freeing(within: plan.coverage(of: [10, 11, 13, 14].map { record($0) })), .free(through: 11, pages: 2, firstMissing: 12))
        XCTAssertEqual(plan.acknowledgement.freeing(within: plan.coverage(of: [])), .skip(reason: "the oldest page did not arrive", firstMissing: 10))
    }

    /// After a new pairing the pages carry the fixed ID, so a plan asked for with the Bluetooth ID would never match.
    func testPagesOfAnIngestorMatchThePlanOfTheFixedID() async throws {
        let folder = try PageFixtures.makeRoot()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = PendantIDStore(folder: folder)
        _ = try store.resolve(vaultIDs: [], connected: "A")
        let ingestor = try PendantPageIngestor(rootURL: folder.appendingPathComponent("vault"), idStore: store)
        var window = LivePageWindow()
        for index in UInt64(10)...12 {
            let message = PendantStorageBufferTests.makePendantAllMessage(sequence: index, pageIndex: index)
            let ingestion = try await ingestor.ingest(message, deviceID: "B")
            guard case .stored(let record)? = ingestion?.result else { return XCTFail("Expected storage") }
            window.append(record)
        }
        let status = PendantDeviceStatus(totalPages: 100, freePages: 97, oldestFlashPage: 10, newestFlashPage: 12)
        let resolved = try await ingestor.pendantID(connected: "B")
        XCTAssertEqual(resolved, "A")
        XCTAssertEqual(window.plan(status: status, device: resolved, cleanupEnabled: true)?.verified, 10...12)
        XCTAssertNil(window.plan(status: status, device: "B", cleanupEnabled: true))
    }

    func testPartialPlanRejectsGapsAndOtherCountDiscrepancies() {
        var window = LivePageWindow()
        for i in 10...12 { window.append(record(i)) }
        for (first, last, used) in [(10, 14, 3), (10, 13, 2), (10, 13, 0), (9, 13, 4), (11, 14, 3), (13, 10, 3)] {
            let status = PendantDeviceStatus(totalPages: 100, freePages: 100 - used,
                                             oldestFlashPage: first, newestFlashPage: last)
            XCTAssertNil(window.plan(status: status, device: "mac", cleanupEnabled: true))
        }
        window.append(record(14))
        let status = PendantDeviceStatus(totalPages: 100, freePages: 95, oldestFlashPage: 10, newestFlashPage: 15)
        XCTAssertNil(window.plan(status: status, device: "mac", cleanupEnabled: true))
    }

    func testLiveBytesMustStillExistAndMatchTheirHashes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let ingestor = try PendantPageIngestor(rootURL: root)
        let ledger = try PendantPageLedger.shared(rootURL: root)
        var window = LivePageWindow()
        for i in 25109...26265 {
            let id = record(i).identity
            let page = Data(repeating: UInt8(truncatingIfNeeded: i), count: 3920)
            guard case .stored(let stored) = try ledger.ingest(page, for: id) else { return XCTFail() }
            window.append(stored)
        }
        XCTAssertTrue(window.covers(25109...26265, device: "mac"))
        let intact = await ingestor.verifyLivePages(window.records)
        XCTAssertTrue(intact)
        let url = try ledger.rawPageURL(for: record(25110).identity)
        try Data([0]).write(to: url)
        let changed = await ingestor.verifyLivePages(window.records)
        XCTAssertFalse(changed)
        try FileManager.default.removeItem(at: url)
        let missing = await ingestor.verifyLivePages(window.records)
        XCTAssertFalse(missing)
        try ledger.markFailed(record(25109).identity, reason: "invalid")
        XCTAssertFalse(ingestor.stillStored(window.records))
    }
}
