import XCTest
@testable import PendantKit

final class PendantSyncHistoryTests: XCTestCase {
    func testOnlyFreshSameCapacityStatusAfterWriteCanShowReduction() {
        var check = PendantStorageCheck(requestedThrough: 99, requestedCount: 50, usedBefore: 50)
        check.observe((12, 100, 0), after: 11, capacity: 100)
        XCTAssertNil(check.reduction)
        check.writeCompleted = true
        check.observe((10, 100, 0), after: 11, capacity: 100)
        check.observe((12, 200, 0), after: 11, capacity: 100)
        XCTAssertNil(check.usedAfter)
        check.observe((13, 100, 51), after: 11, capacity: 100)
        XCTAssertNil(check.reduction)
        check.observe((14, 100, 4), after: 11, capacity: 100)
        XCTAssertEqual(check.reduction, 46)
        check.usedBefore = nil
        XCTAssertNil(check.reduction)
    }

    func testPriorRangesSurviveRestartWithoutCountingHolesOrOtherPendants() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let history = PendantSyncHistory(root: root)
        let device = UUID()
        var prior = PendantSyncReport(device: device, started: Date())
        prior.unreadableIndices = IndexSet(20250...21539)
        prior.readableIndices = IndexSet(21544...23517)
        prior.readableIndices.remove(23000)
        _ = try await history.append(prior)
        var other = PendantSyncReport(device: UUID(), started: Date())
        other.readableIndices = IndexSet(23000...24000)
        _ = try await history.append(other)
        var batch = PendantSyncReport(device: device, started: Date())
        batch.unreadableIndices = IndexSet(20250...22994)
        batch.readableIndices = IndexSet(22995...23540)
        let saved = try await PendantSyncHistory(root: root).append(batch)
        XCTAssertEqual(saved.previouslyRead.count, 522)
        XCTAssertFalse(saved.previouslyRead.contains(23000))
        XCTAssertEqual(saved.previouslyFlagged.count, 1290)
        XCTAssertEqual(saved.flaggedAfterRead.count, 1451)
    }

    func testAReportWithoutFreedPagesCanStillBeRead() throws {
        var report = PendantSyncReport(device: UUID(), started: Date(timeIntervalSince1970: 0))
        let old = try JSONEncoder().encode(report)
        XCTAssertFalse(String(decoding: old, as: UTF8.self).contains("freedDuringRead"))
        XCTAssertNil(try JSONDecoder().decode(PendantSyncReport.self, from: old).freedDuringRead)
        report.storage.skippedReason = "sync interrupted"
        XCTAssertEqual(report.cleanupText, report.storage.message)
        report.freedDuringRead = 40
        XCTAssertEqual(report.cleanupText, "The Pendant freed 40 pages during the read. Cleanup skipped: sync interrupted.")
        XCTAssertEqual(try JSONDecoder().decode(PendantSyncReport.self, from: JSONEncoder().encode(report)).freedDuringRead, 40)
    }

    func testTheCleanupReportNamesTheFirstMissingPage() throws {
        var lowered = PendantStorageCheck(requestedThrough: 6, requestedCount: 2, usedBefore: 5, usedAfter: 3, writeCompleted: true)
        XCTAssertFalse(lowered.message.contains("not on this Mac"))
        lowered.firstMissingPage = 7
        XCTAssertEqual(lowered.message, "Pendant reports 2 fewer pages in use (2 pages submitted for cleanup). "
            + "Page 7 is not on this Mac, so it and every later page stay on the Pendant.")
        XCTAssertFalse(lowered.oldestPageMissing, "something was freed")
        let skipped = PendantStorageCheck(skippedReason: "the oldest page did not arrive", firstMissingPage: 5)
        XCTAssertEqual(skipped.message, "Cleanup skipped: the oldest page did not arrive. "
            + "Page 5 is not on this Mac, so it and every later page stay on the Pendant.")
        XCTAssertTrue(skipped.oldestPageMissing)
        XCTAssertFalse(PendantStorageCheck(skippedReason: "sync interrupted").oldestPageMissing)
        let old = try JSONDecoder().decode(PendantStorageCheck.self, from: Data(#"{"requestedCount":0,"writeCompleted":false}"#.utf8))
        XCTAssertNil(old.firstMissingPage)
    }

    func testTheCleanupReportSaysWhyPagesStay() {
        var check = PendantStorageCheck(requestedThrough: 6, requestedCount: 2, usedBefore: 5, usedAfter: 3, writeCompleted: true)
        check.stop = PageStop(index: 7, reason: "not confirmed")
        XCTAssertEqual(check.message, "Pendant reports 2 fewer pages in use (2 pages submitted for cleanup). "
            + "Page 7 and every later page stay on the Pendant: not confirmed.")
    }

    func testTheResultOfATestSaysWhatHappened() {
        let refused = FreeingTestResult(askedThrough: 9, check: PendantStorageCheck(skippedReason: "page 9 is not one of the checked pages 1 to 4"), details: "")
        XCTAssertFalse(refused.sent)
        XCTAssertTrue(refused.message.contains("page 9 is not one of"))
        let notRun = FreeingTestResult(askedThrough: 9, check: nil, details: "Pendant unavailable or already syncing.")
        XCTAssertFalse(notRun.sent)
        XCTAssertEqual(notRun.message, "Nothing was freed. Pendant unavailable or already syncing.")
        let done = FreeingTestResult(askedThrough: 6, check: PendantStorageCheck(requestedThrough: 6, requestedCount: 2, usedBefore: 5, usedAfter: 3,
                                                                              writeCompleted: true, oldestBefore: 5, oldestAfter: 7, outcome: .exact), details: "")
        XCTAssertTrue(done.wentAsAsked)
        XCTAssertFalse(refused.wentAsAsked)
        XCTAssertTrue(done.sent)
        XCTAssertEqual([done.oldestBefore, done.oldestAfter, done.usedBefore, done.usedAfter], [5, 7, 5, 3])
        XCTAssertTrue(done.message.contains("oldest page 5 before, 7 after"))
    }

    func testTheMissingPagesAreSavedAndAnOldReportStillDecodes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let history = PendantSyncHistory(root: root)
        let file = root.appendingPathComponent("sync-history.json")
        _ = try await history.append(PendantSyncReport(device: UUID(), started: Date()))
        let old = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(old.contains("missing"), "a report without the number looks like one from before the field existed")
        var report = PendantSyncReport(device: UUID(), started: Date())
        report.missing = 2
        _ = try await history.append(report)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let saved = try decoder.decode([PendantSyncReport].self, from: Data(contentsOf: file))
        XCTAssertEqual(saved.map(\.missing), [nil, 2])
    }

    func testTenSecondWindowsSeparateFlaggedPagesFromReadTiming() {
        var report = PendantSyncReport(device: UUID(), started: Date())
        report.note(index: 1, elapsed: 0, ingestDelay: nil)
        report.note(index: 2, elapsed: 9.99, ingestDelay: 0.002)
        report.note(index: 3, elapsed: 10, ingestDelay: 0.005)
        XCTAssertEqual(report.windows.map(\.readable), [1, 1])
        XCTAssertEqual(report.windows.map(\.flagged), [1, 0])
        XCTAssertEqual(report.windows.map(\.ingestMilliseconds), [2, 5])
    }
}
