import Foundation
import XCTest
@testable import PendantKit

/// What must be true before the Pendant is told to free pages.
final class BeforeFreeingTests: XCTestCase {
    private var root: URL!
    override func setUpWithError() throws { root = try PageFixtures.makeRoot("freeing") }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        private var failing: String?
        func take() -> [String] { lock.withLock { defer { lines = [] }; return lines } }
        func fail(on name: String?) { lock.withLock { failing = name } }
        func note(_ kind: String, _ url: URL) throws {
            try lock.withLock {
                if url.lastPathComponent == failing { throw POSIXError(.EIO) }
                lines.append("\(kind) \(url.lastPathComponent)")
            }
        }
        var disk: DiskFlush {
            DiskFlush(handOver: { try self.note("file", $0); try DiskFlush.disk.handOver($0) },
                      writeOut: { try self.note("drive", $0); try DiskFlush.disk.writeOut($0) })
        }
    }

    private func id(_ n: Int) -> PendantPageIdentity { PendantPageIdentity(deviceID: "dev", sessionID: "ses", runID: "run", sequence: n, pageIndex: n) }

    func testFlushPutsNewPagesTheirFoldersAndTheListsOnTheDisk() throws {
        let log = Log(), name = root.lastPathComponent
        let ledger = try PendantPageLedger(rootURL: root, journalCompactionThreshold: 5_000, disk: log.disk)
        for n in 0..<2 { _ = try ledger.ingest(Data("\(n)".utf8), for: id(n)) }
        XCTAssertEqual(log.take(), [], "storing a page does not wait for the drive")

        try ledger.flush()
        let first = log.take()
        XCTAssertEqual(first.sorted(), ["drive \(name)", "file 0-0.raw", "file 1-1.raw", "file dev", "file pendant-page-ledger.journal",
                                        "file raw-pages", "file run", "file ses"])
        XCTAssertEqual(first.last, "drive \(name)", "the drive writes out after it has everything")

        _ = try ledger.ingest(Data("0".utf8), for: id(0))
        _ = try ledger.ingest(Data("2".utf8), for: id(2))
        try ledger.flush()
        XCTAssertEqual(log.take().filter { $0.hasSuffix(".raw") }, ["file 2-2.raw"])

        // A page that an earlier run stored, perhaps without a flush, and that arrives again.
        let next = try PendantPageLedger(rootURL: root, journalCompactionThreshold: 5_000, disk: log.disk)
        _ = try next.ingest(Data("1".utf8), for: id(1))
        try next.flush()
        XCTAssertEqual(log.take().filter { $0.hasSuffix(".raw") }, ["file 1-1.raw"])
    }

    func testAnErrorIsReportedAndThePageIsTriedAgain() throws {
        let log = Log()
        let ledger = try PendantPageLedger(rootURL: root, journalCompactionThreshold: 5_000, disk: log.disk)
        _ = try ledger.ingest(Data("0".utf8), for: id(0))
        for name in ["0-0.raw", "run", "pendant-page-ledger.journal", root.lastPathComponent] {
            log.fail(on: name)
            XCTAssertThrowsError(try ledger.flush(), name)
        }
        log.fail(on: nil)
        _ = log.take()
        try ledger.flush()
        XCTAssertTrue(log.take().contains("file 0-0.raw"))
    }

    func testAMissingPageStopsTheFlushUnlessTheUserDeletedIt() throws {
        let ledger = try PendantPageLedger(rootURL: root)
        for n in 0..<2 { _ = try ledger.ingest(Data("\(n)".utf8), for: id(n)) }
        try FileManager.default.removeItem(at: ledger.rawPageURL(for: id(0)))
        XCTAssertThrowsError(try ledger.flush())
        try ledger.remove([id(0)])
        XCTAssertNoThrow(try ledger.flush())
    }

    func testTheSnapshotIsOnTheDiskBeforeTheJournalGoes() throws {
        let log = Log()
        let ledger = try PendantPageLedger(rootURL: root, journalCompactionThreshold: 2, disk: log.disk)
        _ = try ledger.ingest(Data("0".utf8), for: id(0))
        log.fail(on: "pendant-page-ledger.json.new")
        _ = try ledger.ingest(Data("1".utf8), for: id(1))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("pendant-page-ledger.journal").path))
        XCTAssertEqual(try PendantPageLedger(rootURL: root).recordCount, 2)
        log.fail(on: nil)
        _ = try ledger.ingest(Data("2".utf8), for: id(2))
        XCTAssertEqual(log.take(), ["drive pendant-page-ledger.json.new", "drive \(root.lastPathComponent)"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("pendant-page-ledger.journal").path))
        XCTAssertEqual(try PendantPageLedger(rootURL: root).recordCount, 3)
    }

    func testWhatArrivesDuringTheFlushCanOnlyStopTheFreeing() {
        var coverage = PageCoverage()
        coverage.setRange(oldest: 5, newest: 8)
        var tracker = StoredPageAckTracker()
        for n in 5...7 { coverage.stored(n); tracker.recordStored(index: UInt64(n)) }
        guard case .free(let upper, _, _) = tracker.freeing(within: coverage) else { return XCTFail("nothing to free") }
        XCTAssertNil(tracker.objection(to: upper, within: coverage))
        tracker.recordStored(index: 8)
        XCTAssertNil(tracker.objection(to: upper, within: coverage))
        tracker.recordEncrypted(index: 6)
        XCTAssertEqual(tracker.objection(to: upper, within: coverage), "a page is encrypted")
    }

    /// Pages 5 to 7 are stored, and the Pendant holds 5 to 8. `during` runs inside the flush.
    @MainActor
    private func decide(connected: Bool = true, waiting: () throws -> Bool = { false }, during: @escaping @MainActor (inout Link) throws -> Void = { _ in }) async -> (PageFreeing, flushes: Int) {
        var coverage = PageCoverage()
        coverage.setRange(oldest: 5, newest: 8)
        var link = Link(connected: connected), flushes = 0
        for n in 5...7 { coverage.stored(n); link.tracker.recordStored(index: UInt64(n)) }
        let result = await BeforeFreeing.decide(
            coverage: coverage, tracker: { link.tracker }, isConnected: { link.connected }, isWanted: { link.wanted },
            pagesWait: waiting, flush: { flushes += 1; await Task.yield(); try during(&link) },
            firstBadPage: { _ in nil }, mayFree: { _ in true }, statusNow: { Self.status(5, used: 4) })
        return (result.freeing, flushes)
    }

    private static func status(_ oldest: Int, used: Int) -> PendantDeviceStatus {
        PendantDeviceStatus(totalPages: 100, freePages: 100 - used, oldestFlashPage: oldest, newestFlashPage: oldest + used)
    }

    /// Pages 5 to 9 are stored and on the disk, and the Pendant holds 5 to 9.
    @MainActor
    private func gated(only: Int? = nil, atMost: Int? = nil, bad: Int? = nil, refused: Set<Int> = [], now: PendantDeviceStatus? = status(5, used: 5),
                       during: @escaping @MainActor (inout Set<Int>) -> Void = { _ in }) async -> FreeingDecision {
        var coverage = PageCoverage(), tracker = StoredPageAckTracker(), refused = refused
        coverage.setRange(oldest: 5, newest: 9)
        for n in 5...9 { coverage.stored(n); tracker.recordStored(index: UInt64(n)) }
        return await BeforeFreeing.decide(
            coverage: coverage, tracker: { tracker }, isConnected: { true }, isWanted: { true }, pagesWait: { false }, flush: {}, onlyThrough: only, atMost: atMost,
            firstBadPage: { range in bad.flatMap { range.contains($0) ? PageStop(index: $0, reason: "bad file") : nil } },
            mayFree: { !refused.contains($0) }, statusNow: { during(&refused); return now })
    }

    @MainActor
    func testFreeingStopsBeforeTheFirstPageThatFails() async {
        let all = await gated()
        XCTAssertEqual(all, FreeingDecision(freeing: .free(through: 8, pages: 4)), "the newest page stays")
        let one = await gated(only: 9)
        XCTAssertEqual(one.freeing, .skip(reason: BeforeFreeing.newestStays))
        let gate = await gated(refused: [8, 6])
        XCTAssertEqual(gate, FreeingDecision(freeing: .free(through: 5, pages: 1), stop: PageStop(index: 6, reason: BeforeFreeing.gateClosed)))
        let file = await gated(bad: 7, refused: [9])
        XCTAssertEqual(file, FreeingDecision(freeing: .free(through: 6, pages: 2), stop: PageStop(index: 7, reason: "bad file")))
        let oldestRefused = await gated(refused: [5])
        XCTAssertEqual(oldestRefused.freeing, .skip(reason: BeforeFreeing.gateClosed))
        let oldestBad = await gated(bad: 5)
        XCTAssertEqual(oldestBad.freeing, .skip(reason: "bad file"))
    }

    @MainActor
    func testThePageNumbersMustStillBeTheSame() async {
        let wrong: [PendantDeviceStatus?] = [
            nil, PendantDeviceStatus(), Self.status(0, used: 10), Self.status(4, used: 9), // began again, or other pages
            Self.status(5, used: 3), Self.status(10, used: 5), // pages that were there are gone
            PendantDeviceStatus(totalPages: 100, freePages: 95, oldestFlashPage: 5, newestFlashPage: 50),
        ]
        for status in wrong {
            let result = await gated(now: status)
            XCTAssertEqual(result.freeing, .skip(reason: BeforeFreeing.numbersChanged), "\(String(describing: status))")
        }
        let newer = await gated(now: Self.status(5, used: 8))
        XCTAssertEqual(newer.freeing, .free(through: 9, pages: 5), "new pages came")
        // The Pendant itself dropped the two oldest pages.
        let dropped = await gated(now: Self.status(7, used: 5))
        XCTAssertEqual(dropped.freeing, .free(through: 9, pages: 3))
        let last = await gated(now: Self.status(9, used: 1))
        XCTAssertEqual(last.freeing, .skip(reason: BeforeFreeing.newestStays))
    }

    @MainActor
    func testTheGateIsAskedAgainAtTheEnd() async {
        let result = await gated { $0.insert(6) }
        XCTAssertEqual(result.freeing, .skip(reason: BeforeFreeing.gateClosed))
    }

    @MainActor
    func testATestFreesExactlyUpToItsPageOrNothing() async {
        let exact = await gated(only: 6, bad: 7, refused: [8])
        XCTAssertEqual(exact, FreeingDecision(freeing: .free(through: 6, pages: 2)), "what comes later does not matter")
        for index in [-1, 0, 4, 10, Int.max] {
            let outside = await gated(only: index)
            XCTAssertEqual(outside.freeing, .skip(reason: "page \(index) is not one of the checked pages 5 to 9"))
        }
        let bad = await gated(only: 8, bad: 7)
        XCTAssertEqual(bad, FreeingDecision(freeing: .skip(reason: "bad file"), stop: PageStop(index: 7, reason: "bad file")))
        let refused = await gated(only: 8, refused: [7])
        XCTAssertEqual(refused.freeing, .skip(reason: BeforeFreeing.gateClosed))
    }

    @MainActor
    func testACheckpointFreesNoPageAfterItsLimit() async {
        let limited = await gated(atMost: 7)
        XCTAssertEqual(limited, FreeingDecision(freeing: .free(through: 7, pages: 3)))
        let below = await gated(atMost: 4)
        guard case .skip = below.freeing else { return XCTFail("nothing is left to free") }
        // It only lowers the limit. Every other check still counts.
        let high = await gated(atMost: 50)
        XCTAssertEqual(high.freeing, .free(through: 8, pages: 4))
        let bad = await gated(atMost: 7, bad: 6)
        XCTAssertEqual(bad.freeing, .free(through: 5, pages: 1))
        let refused = await gated(atMost: 7, refused: [5])
        XCTAssertEqual(refused.freeing, .skip(reason: BeforeFreeing.gateClosed))
        let test = await gated(only: 8, atMost: 7)
        guard case .skip = test.freeing else { return XCTFail("a test frees exactly its pages, or none") }
    }

    func testTheFirstBadPageIsFoundOnTheDisk() async throws {
        let ingestor = try PendantPageIngestor(rootURL: root), ledger = try PendantPageLedger.shared(rootURL: root)
        var records: [Int: PendantPageRecord] = [:]
        for n in 5...8 {
            guard case .stored(let record) = try ledger.ingest(Data("page \(n)".utf8), for: id(n)) else { return XCTFail("not stored") }
            records[n] = record
        }
        func first(_ records: [Int: PendantPageRecord], _ range: ClosedRange<Int> = 5...8) async -> Int? {
            await ingestor.firstBadPage(in: range, pages: PagesOfRead(Array(records.values)).pages)?.index
        }
        let none = await first(records)
        XCTAssertNil(none)
        var gap = records
        gap[6] = nil
        let notStored = await first(gap)
        XCTAssertEqual(notStored, 6, "the Pendant could not read it, and there is no copy")

        try Data("page".utf8).write(to: ledger.rawPageURL(for: id(8)))
        let short = await first(records), before = await first(records, 5...7)
        XCTAssertEqual(short, 8)
        XCTAssertNil(before)
        try FileManager.default.removeItem(at: ledger.rawPageURL(for: id(7)))
        let missing = await first(records)
        XCTAssertEqual(missing, 7)
        try ledger.remove([id(5)])
        let deleted = await first(records)
        XCTAssertEqual(deleted, 5)
    }

    private struct Link { var tracker = StoredPageAckTracker(), connected = true, wanted = true; init(connected: Bool) { self.connected = connected } }

    @MainActor
    func testPagesAreFreedOnlyAfterTheyAreOnTheDisk() async {
        let (result, flushes) = await decide()
        XCTAssertEqual(result, .free(through: 7, pages: 3))
        XCTAssertEqual(flushes, 1)
        let (failed, _) = await decide { _ in throw POSIXError(.EIO) }
        XCTAssertEqual(failed, .skip(reason: "the stored pages could not be written to the disk"))
    }

    @MainActor
    func testEverythingIsAskedAgainAfterTheFlush() async {
        let (more, _) = await decide { $0.tracker.recordStored(index: 8) }
        XCTAssertEqual(more, .free(through: 7, pages: 3), "page 8 is perhaps not on the disk")
        let (encrypted, _) = await decide { $0.tracker.recordEncrypted(index: 6) }
        XCTAssertEqual(encrypted, .skip(reason: "a page is encrypted"))
        let (lost, _) = await decide { $0.connected = false }
        XCTAssertEqual(lost, .skip(reason: "sync interrupted"))
        let (off, _) = await decide { $0.wanted = false }
        XCTAssertEqual(off, .skip(reason: "freeing was turned off during the sync"))
        let (both, _) = await decide { $0.connected = false; $0.wanted = false }
        XCTAssertEqual(both, .skip(reason: "sync interrupted"))
    }

    @MainActor
    func testNothingIsFreedWhileAClashingPageWaits() async throws {
        let ledger = try PendantPageLedger(rootURL: root)
        XCTAssertFalse(try ledger.hasConflictingPages(), "no folder, no clash")
        _ = try ledger.ingest(Data("first".utf8), for: id(6))
        XCTAssertThrowsError(try ledger.ingest(Data("second".utf8), for: id(6)))

        // After a restart, and with a tracker of a new read that saw no clash.
        let next = try PendantPageLedger(rootURL: root)
        let (result, flushes) = await decide(waiting: { try next.hasConflictingPages() })
        XCTAssertEqual(result, .skip(reason: BeforeFreeing.clashWaits))
        XCTAssertEqual(flushes, 0)
        XCTAssertTrue(BeforeFreeing.clashWaits.contains("RawPageVault/conflicting-pages"))

        // A person moves the page out. The log stays, and does not count.
        for file in try files(in: next.conflictingPagesFolder) where file.pathExtension == "raw" {
            try FileManager.default.moveItem(at: file, to: root.appendingPathComponent(file.lastPathComponent))
        }
        XCTAssertEqual(try files(in: next.conflictingPagesFolder).map(\.lastPathComponent), [PendantPageLedger.conflictLogName])
        let (after, _) = await decide(waiting: { try next.hasConflictingPages() })
        XCTAssertEqual(after, .free(through: 7, pages: 3))
    }

    @MainActor
    func testAClashDuringTheFlushStopsTheFreeing() async throws {
        let ledger = try PendantPageLedger(rootURL: root), page = id(6)
        _ = try ledger.ingest(Data("first".utf8), for: page)
        let (result, flushes) = await decide(waiting: { try ledger.hasConflictingPages() }) { _ in
            _ = try? ledger.ingest(Data("second".utf8), for: page)
        }
        XCTAssertEqual(result, .skip(reason: BeforeFreeing.clashWaits))
        XCTAssertEqual(flushes, 1)
    }

    @MainActor
    func testAClashFolderThatCannotBeReadStopsTheFreeing() async throws {
        let ledger = try PendantPageLedger(rootURL: root), folder = ledger.conflictingPagesFolder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
        let (result, _) = await decide(waiting: { try ledger.hasConflictingPages() })
        XCTAssertEqual(result, .skip(reason: BeforeFreeing.clashUnknown))
    }

    private func files(in folder: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
    }

    @MainActor
    func testNothingIsFlushedWhenNothingMayBeFreed() async {
        let (result, flushes) = await decide(connected: false)
        XCTAssertEqual(result, .skip(reason: "sync interrupted"))
        XCTAssertEqual(flushes, 0)
        let none = await BeforeFreeing.decide(coverage: PageCoverage(), tracker: { StoredPageAckTracker() }, isConnected: { true }, isWanted: { true },
                                              pagesWait: { false }, flush: { XCTFail("there is nothing to free") },
                                              firstBadPage: { _ in nil }, mayFree: { _ in true }, statusNow: { nil })
        XCTAssertEqual(none.freeing, .skip(reason: "no eligible pages"))
    }

    func testUnreadablePagesAreCountedAndDoNotHideAnotherProblem() {
        func outcome(_ unreadable: Int, missing: Int = 0) -> SyncOutcome {
            SyncOutcome(SyncReadEnd(reportFinish: "caughtUp", batchNeeded: true, batchRan: true, batchTarget: 9, planTarget: nil, pagesReceived: 9,
                                    statusArrived: true, failures: 0, missing: missing, encrypted: 0, freedPages: 0, freeingEnabled: true,
                                    reachedEnd: true, oldestPageMissing: false, unreadable: unreadable))
        }
        XCTAssertNil(outcome(0).problem)
        XCTAssertEqual(outcome(1).problem, "1 page is saved but could not be read.")
        XCTAssertEqual(outcome(3).problem, "3 pages are saved but could not be read.")
        XCTAssertEqual(outcome(3, missing: 1).problem, "1 page did not arrive. It stays on the Pendant. 3 pages are saved but could not be read.")
        XCTAssertTrue(outcome(3).completedRead)
        XCTAssertTrue(outcome(3).succeeded)
    }

    func testOnlyOneCopyHoldsALibraryFolder() throws {
        let folder = root.appendingPathComponent("Library")
        var first: LibraryLock?
        if case .held(let lock) = LibraryLock.take(in: folder) { first = lock }
        XCTAssertNotNil(first)
        guard case .usedByAnotherCopy = LibraryLock.take(in: folder, waiting: 0.2) else { return XCTFail("a second copy got the lock") }
        guard case .held = LibraryLock.take(in: root.appendingPathComponent("Other")) else { return XCTFail("another folder is free") }
        first = nil
        guard case .held = LibraryLock.take(in: folder) else { return XCTFail("the lock ends with its owner") }
        guard case .unavailable = LibraryLock.take(in: URL(fileURLWithPath: "/dev/null/x")) else { return XCTFail("no lock can be made there") }
    }
}
