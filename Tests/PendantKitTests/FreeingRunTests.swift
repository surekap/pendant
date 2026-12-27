import Foundation
import XCTest
@testable import PendantKit

/// The steps around the delete command, with a real vault and a fake pendant.
@MainActor
final class FreeingRunTests: XCTestCase {
    private var root: URL!
    private var vault: PendantPageIngestor!
    private var pages = PagesOfRead()
    private var coverage = PageCoverage()
    private var tracker = StoredPageAckTracker()

    override func setUp() async throws {
        root = try PageFixtures.makeRoot("run")
        vault = try PendantPageIngestor(rootURL: root)
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private final class FakePendant: FreeingLink {
        var isOpen = true, isWritten = true
        var status: (time: Double, status: PendantDeviceStatus)?
        var held = Array(5...9)
        var sent: [UInt32] = []
        /// What the delete command does. The normal one frees up to the index.
        var erase: (FakePendant, Int) -> Void = { pendant, index in pendant.held.removeAll { $0 <= index } }
        var beforeSend: () -> Void = {}
        var accepts = true
        /// Replaces the answer after the command.
        var answer: PendantDeviceStatus?
        var asked = 0

        func askStatus() -> Bool {
            asked += 1
            let normal = PendantDeviceStatus(totalPages: 100, freePages: 100 - held.count, oldestFlashPage: held.first, newestFlashPage: held.last.map { $0 + 1 })
            status = (ProcessInfo.processInfo.systemUptime + 0.000_001, sent.isEmpty ? normal : answer ?? normal)
            return true
        }
        func sendDelete(through index: UInt32) -> Bool {
            beforeSend()
            guard accepts else { return false }
            sent.append(index)
            erase(self, Int(index))
            return true
        }
    }

    private static func message(_ index: Int, page: Data?, error: UInt64 = 0) -> Data {
        var buffer = Data()
        for (field, value) in [(2, 1), (3, 1), (4, index), (5, index)] { ProtobufWire.appendVarintField(UInt64(field), value: UInt64(value), to: &buffer) }
        if let page { ProtobufWire.appendBytesField(6, value: page, to: &buffer) }
        if error != 0 { ProtobufWire.appendVarintField(7, value: error, to: &buffer) }
        var message = Data()
        ProtobufWire.appendBytesField(2, value: buffer, to: &message)
        return message
    }

    private func page(_ index: Int) -> Data { PageFixtures.silentPage(timestamp: UInt64(1_000 + index)) }

    /// Reads pages 5 to 9 as a sync does. The given pages cannot be read by the pendant.
    private func read(unreadable: Set<Int> = [], withError: Set<Int> = []) async throws {
        (pages, coverage, tracker) = (PagesOfRead(), PageCoverage(), StoredPageAckTracker())
        coverage.setRange(oldest: 5, newest: 9)
        for n in 5...9 {
            if unreadable.contains(n) {
                let message = Self.message(n, page: nil, error: 3)
                coverage.flagged(n)
                if let copy = await vault.storedCopy(ofFlagged: message, deviceID: "dev") { pages.noteCopy(copy) }
                continue
            }
            let arrived = try await vault.ingest(Self.message(n, page: page(n), error: withError.contains(n) ? 3 : 0), deviceID: "dev")
            let ingestion = try XCTUnwrap(arrived)
            pages.note(ingestion)
            coverage.stored(n)
            tracker.recordStored(index: UInt64(n), summary: ingestion.summary)
        }
    }

    private func run(_ pendant: FakePendant, through: Int? = nil, wanted: Bool = true, wait: TimeInterval = 0.3,
                     mayFree: @escaping @MainActor (PendantPageIdentity, String) -> Bool = { _, _ in true }) async -> PendantStorageCheck {
        await FreeingRun(link: pendant, vault: vault, stop: vault.freeingStop, coverage: coverage, pages: pages, tracker: { self.tracker },
                         request: FreeingRequest(isWanted: { wanted }, mayFree: mayFree, onlyThrough: through, atMost: nil), statusWait: 0.3, resultWait: wait).run()
    }

    func testAnExactResultLeavesNoStop() async throws {
        try await read()
        let pendant = FakePendant(), stop = vault.freeingStop
        var stopWhenSent: FreeingStop.Sent?
        pendant.beforeSend = { stopWhenSent = stop.sent }
        let check = await run(pendant)
        XCTAssertEqual(pendant.sent, [8], "the newest page stays")
        XCTAssertEqual(stopWhenSent, FreeingStop.Sent(through: 8, pages: 4, oldest: 5, newest: 9, used: 5, total: 100), "noted before the command")
        XCTAssertEqual(check.outcome, .exact)
        XCTAssertEqual([check.oldestBefore, check.oldestAfter, check.usedBefore, check.usedAfter], [5, 9, 5, 1])
        XCTAssertFalse(stop.isSet)
    }

    func testOnlyTheAskedPagesAreFreedInATest() async throws {
        try await read()
        let pendant = FakePendant()
        let check = await run(pendant, through: 6)
        XCTAssertEqual(pendant.sent, [6])
        XCTAssertEqual(check.outcome, .exact)
        let outside = FakePendant()
        _ = await run(outside, through: 20)
        XCTAssertEqual(outside.sent, [])
    }

    func testTheGateGetsTheHashOfEachPageAndStopsTheCommand() async throws {
        try await read()
        let hashes = Dictionary(uniqueKeysWithValues: (5...9).map { ($0, PendantPageLedger.sha256Hex(page($0))) })
        let pendant = FakePendant()
        let check = await run(pendant) { $0.pageIndex != 7 && hashes[$0.pageIndex] == $1 }
        XCTAssertEqual(pendant.sent, [6])
        XCTAssertEqual(check.stop?.index, 7)
        let refused = FakePendant()
        _ = await run(refused) { _, _ in false }
        XCTAssertEqual(refused.sent, [])
        let off = FakePendant()
        _ = await run(off, wanted: false)
        XCTAssertEqual(off.sent, [])
    }

    func testADamagedFileStopsTheCommand() async throws {
        try await read()
        let pendant = FakePendant()
        try Data("x".utf8).write(to: root.appendingPathComponent("raw-pages/dev/1/1/5-5.raw"))
        let check = await run(pendant)
        XCTAssertEqual(pendant.sent, [])
        XCTAssertEqual(check.stop?.index, 5)
    }

    func testAWrongResultStopsFreeingUntilATestGoesAsAsked() async throws {
        let wrong: [(String, (FakePendant, Int) -> Void)] = [
            ("everything is gone", { pendant, _ in pendant.held = [] }),
            ("the count began again", { pendant, _ in pendant.held = [0, 1] }),
            ("one page too many", { pendant, index in pendant.held.removeAll { $0 <= index + 1 } }),
            ("newer pages are gone", { pendant, _ in pendant.held = [7] }),
            ("the numbers do not fit", { pendant, _ in pendant.answer = PendantDeviceStatus(totalPages: 100, freePages: 98, oldestFlashPage: 7, newestFlashPage: 90) }),
        ]
        for (name, erase) in wrong {
            try await read()
            let pendant = FakePendant()
            pendant.erase = erase
            let check = await run(pendant, through: 6)
            XCTAssertEqual(check.outcome, .wrong, name)
            XCTAssertTrue(vault.freeingStop.isSet, name)

            // Also in a new app, and also when the pendant then looks normal.
            let next = FakePendant()
            let blocked = await run(next)
            XCTAssertEqual(next.sent, [], name)
            XCTAssertEqual(blocked.skippedReason, FreeingRun.stopped, name)
            let test = FakePendant()
            let good = await run(test, through: 6)
            XCTAssertEqual(good.outcome, .exact, name)
            XCTAssertFalse(vault.freeingStop.isSet, name)
        }
    }

    func testALostLinkLeavesTheStopUntilThePendantShowsTheExactResult() async throws {
        try await read()
        let pendant = FakePendant()
        pendant.erase = { pendant, index in pendant.held.removeAll { $0 <= index }; pendant.isOpen = false }
        let check = await run(pendant, through: 6)
        XCTAssertEqual(check.outcome, .unknown)
        XCTAssertTrue(check.message.contains("not known"))
        XCTAssertTrue(vault.freeingStop.isSet)

        // The command had no effect: that is not an exact result.
        let unchanged = FakePendant()
        let blocked = await run(unchanged)
        XCTAssertEqual(blocked.skippedReason, FreeingRun.stopped)
        XCTAssertEqual(unchanged.sent, [])
        // The same pendant, linked again.
        pendant.erase = { pendant, index in pendant.held.removeAll { $0 <= index } }
        (pendant.isOpen, pendant.sent) = (true, [])
        let later = await run(pendant)
        XCTAssertEqual(later.outcome, .exact)
        XCTAssertEqual(pendant.sent, [8])
        XCTAssertFalse(vault.freeingStop.isSet)
    }

    func testNoEffectIsUnknownAndSetsTheStop() async throws {
        try await read()
        let pendant = FakePendant()
        pendant.erase = { _, _ in }
        let check = await run(pendant)
        XCTAssertEqual(check.outcome, .unknown)
        XCTAssertTrue(vault.freeingStop.isSet)
    }

    func testPagesRecordedMeanwhileDoNotSpoilAnExactResult() async throws {
        try await read()
        let pendant = FakePendant()
        pendant.erase = { pendant, index in pendant.held.removeAll { $0 <= index }; pendant.held += 10...15 }
        let check = await run(pendant, through: 6)
        XCTAssertEqual(check.outcome, .exact)
    }

    func testNothingIsSentWithoutTheNoteOnTheDisk() async throws {
        try await read()
        let pendant = FakePendant()
        let stop = FreeingStop(folder: root, disk: DiskFlush(handOver: { _ in }, writeOut: { _ in throw POSIXError(.EIO) }))
        let check = await FreeingRun(link: pendant, vault: vault, stop: stop, coverage: coverage, pages: pages, tracker: { self.tracker },
                                     request: FreeingRequest(isWanted: { true }, mayFree: { _, _ in true }, onlyThrough: nil, atMost: nil), statusWait: 0.3, resultWait: 0.3).run()
        XCTAssertEqual(check.skippedReason, FreeingRun.notNoted)
        XCTAssertEqual(pendant.sent, [])
    }

    func testACommandThatDidNotGoOutChangesNoStop() async throws {
        try await read()
        let pendant = FakePendant()
        pendant.accepts = false
        _ = await run(pendant)
        XCTAssertFalse(vault.freeingStop.isSet)
        let earlier = FreeingStop.Sent(outcome: .wrong, through: 1, pages: 1, oldest: 1, newest: 3, used: 3, total: 100)
        try vault.freeingStop.save(earlier)
        _ = await run(pendant, through: 6)
        XCTAssertEqual(vault.freeingStop.sent, earlier)
        try Data("damaged".utf8).write(to: vault.freeingStop.file)
        let damaged = await run(FakePendant())
        XCTAssertEqual(damaged.skippedReason, FreeingRun.stopped)
    }

    func testAnUnreadablePageIsNamed() async throws {
        try await read(unreadable: [7])
        let pendant = FakePendant()
        let check = await run(pendant)
        XCTAssertEqual(pendant.sent, [6])
        XCTAssertEqual(check.stop?.index, 7)
        XCTAssertEqual(check.stop?.isUnreadable, true)
        // Data that came with an error can be incomplete.
        try await read(withError: [7])
        let error = FakePendant()
        let incomplete = await run(error)
        XCTAssertEqual(error.sent, [6])
        XCTAssertEqual(incomplete.stop?.isUnreadable, true)
    }

    func testACopyFromAnEarlierReadCountsWhenItIsAWholePage() async throws {
        try await read()
        try await read(unreadable: [7])
        let pendant = FakePendant()
        _ = await run(pendant)
        XCTAssertEqual(pendant.sent, [8])
    }

    /// The pendant holds the released page, not the stored one, so the gate must judge the released one.
    func testTheGateJudgesTheReleasedPage() async throws {
        let first = Self.message(7, page: PageFixtures.silentPage(timestamp: 1))
        _ = try await vault.ingest(first, deviceID: "dev")
        _ = try? await vault.ingest(Self.message(7, page: page(7)), deviceID: "dev")
        let released = try await vault.releaseConflictingPages()
        XCTAssertEqual(released, 1)
        try await read()
        let stored = PendantPageLedger.sha256Hex(PageFixtures.silentPage(timestamp: 1)), arrived = PendantPageLedger.sha256Hex(page(7))
        let onlyStored = FakePendant()
        _ = await run(onlyStored) { $0.pageIndex != 7 || $1 == stored }
        XCTAssertEqual(onlyStored.sent, [6])
        let both = FakePendant()
        _ = await run(both) { $0.pageIndex != 7 || $1 == arrived }
        XCTAssertEqual(both.sent, [8])
    }
}
