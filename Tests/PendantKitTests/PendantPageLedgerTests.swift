import Foundation
import XCTest
@testable import PendantKit

final class PendantPageLedgerTests: XCTestCase {
    // MARK: journal and recovery

    private func tempVault() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("ledger-journal-\(UUID().uuidString)", isDirectory: true)
    }

    private func pageIdentity(_ n: Int) -> PendantPageIdentity {
        PendantPageIdentity(deviceID: "dev", sessionID: "7", runID: "1", sequence: n, pageIndex: n)
    }

    private func journalLineCount(_ root: URL) -> Int {
        ((try? String(contentsOf: root.appendingPathComponent("pendant-page-ledger.journal"), encoding: .utf8)) ?? "")
            .split(separator: "\n").count
    }

    func testStoringPagesWritesAJournalLineEachAndReopeningReplaysThem() throws {
        let root = tempVault()
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try PendantPageLedger(rootURL: root)
        for n in 1...3 { try ledger.ingest(Data("page \(n)".utf8), for: pageIdentity(n)) }
        try ledger.markFailed(pageIdentity(2), reason: "test")
        try ledger.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("pendant-page-ledger.json").path), "no snapshot rewrite per page")
        XCTAssertEqual(journalLineCount(root), 4)

        let reopened = try PendantPageLedger(rootURL: root)
        XCTAssertEqual(reopened.recordCount, 3)
        XCTAssertEqual(reopened.record(for: pageIdentity(2))?.state, .failed, "a later line replaces an earlier one")
    }

    func testAJournalLineCutShortByACrashIsIgnored() throws {
        let root = tempVault()
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try PendantPageLedger(rootURL: root)
        try ledger.ingest(Data("one".utf8), for: pageIdentity(1))
        let handle = try FileHandle(forWritingTo: root.appendingPathComponent("pendant-page-ledger.journal"))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"identity":{"deviceID":"dev","sess"#.utf8))
        try handle.close()
        XCTAssertEqual(try PendantPageLedger(rootURL: root).recordCount, 1)
    }

    func testALongJournalIsFoldedIntoTheSnapshotAndRemovalRewritesIt() throws {
        let root = tempVault()
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try PendantPageLedger(rootURL: root, journalCompactionThreshold: 3)
        for n in 1...7 { try ledger.ingest(Data("page \(n)".utf8), for: pageIdentity(n)) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("pendant-page-ledger.json").path))
        XCTAssertLessThan(journalLineCount(root), 3)
        XCTAssertEqual(try PendantPageLedger(rootURL: root).recordCount, 7)

        try ledger.remove([pageIdentity(1), pageIdentity(2)])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("pendant-page-ledger.journal").path))
        let reopened = try PendantPageLedger(rootURL: root)
        XCTAssertEqual(reopened.records.map(\.identity.sequence).sorted(), [3, 4, 5, 6, 7])
    }

    func testAJournalLineForAPageWhoseFileIsGoneIsSkipped() throws {
        let root = tempVault()
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try PendantPageLedger(rootURL: root)
        try ledger.ingest(Data("one".utf8), for: pageIdentity(1))
        try ledger.ingest(Data("two".utf8), for: pageIdentity(2))
        try FileManager.default.removeItem(at: try ledger.rawPageURL(for: pageIdentity(1)))
        XCTAssertEqual(try PendantPageLedger(rootURL: root).records.map(\.identity), [pageIdentity(2)])
    }

    func testARawPageWithNoRecordGetsOneWhenTheLedgerOpens() throws {
        let root = tempVault()
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try PendantPageLedger(rootURL: root)
        try ledger.ingest(Data("one".utf8), for: pageIdentity(1))
        // The app stopped after writing this file and before noting it.
        let lost = pageIdentity(5)
        let url = try ledger.rawPageURL(for: lost)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("lost page".utf8).write(to: url)

        let reopened = try PendantPageLedger(rootURL: root)
        XCTAssertEqual(reopened.recordCount, 2)
        let record = try XCTUnwrap(reopened.record(for: lost))
        XCTAssertEqual(record.rawPageHash, PendantPageLedger.sha256Hex(Data("lost page".utf8)))
        XCTAssertEqual(record.state, .received)
        XCTAssertEqual(try PendantPageLedger(rootURL: root).recordCount, 2, "recovered once, not again")
        XCTAssertEqual(journalLineCount(root), 2)
    }

    func testOneLedgerPerFolderSoADeletionCannotUndoAStoredPageOrBringBackADeletedOne() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("shared-ledger-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let client = try PendantPageLedger.shared(rootURL: root)
        let pipeline = try PendantPageLedger.shared(rootURL: root.appendingPathComponent(".", isDirectory: true))
        XCTAssertTrue(client === pipeline, "the same folder gives the same ledger, however the path is spelled")

        func identity(_ n: Int) -> PendantPageIdentity { PendantPageIdentity(deviceID: "d", sessionID: "s", runID: "r", sequence: n, pageIndex: n) }
        try client.ingest(Data("one".utf8), for: identity(1))
        try client.ingest(Data("two".utf8), for: identity(2))
        try pipeline.remove([identity(1)])                       // the user deletes a recording while a sync runs
        try client.ingest(Data("three".utf8), for: identity(3)) // the sync stores one more page
        let onDisk = try PendantPageLedger(rootURL: root).records.map(\.identity).sorted { $0.sequence < $1.sequence }
        XCTAssertEqual(onDisk, [identity(2), identity(3)], "the deleted page stays deleted and the new page is kept")
    }

    func testIngestPersistsRawPageAndReloadsLedger() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let identity = pageIdentity()
        let payload = Data("raw pendant page".utf8)

        let ledger = try PendantPageLedger(rootURL: root)
        let result = try ledger.ingest(payload, for: identity, receivedAt: Date(timeIntervalSince1970: 1_700_000_000))
        guard case .stored(let record) = result else { return XCTFail("Expected initial storage") }
        XCTAssertEqual(record.rawPageHash, "d858298ca1a42cbd6262468712a1c4e3c93e845f0f95c8f4e4a0e34bd025cf39")
        XCTAssertEqual(record.state, .received)
        XCTAssertEqual(try Data(contentsOf: ledger.rawPageURL(for: identity)), payload)

        let reloaded = try PendantPageLedger(rootURL: root)
        XCTAssertEqual(reloaded.record(for: identity), record)
        XCTAssertEqual(reloaded.records.count, 1)
    }

    func testIdenticalIngestIsIdempotentAndDifferentPayloadCollides() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try PendantPageLedger(rootURL: root)
        let identity = pageIdentity()
        let payload = Data([1, 2, 3])
        _ = try ledger.ingest(payload, for: identity)

        guard case .duplicate = try ledger.ingest(payload, for: identity) else {
            return XCTFail("Expected duplicate result")
        }
        XCTAssertThrowsError(try ledger.ingest(Data([4]), for: identity)) { error in
            guard case .payloadCollision(let collisionID, _, _) = error as? PendantPageLedgerError else {
                return XCTFail("Expected payload collision, got \(error)")
            }
            XCTAssertEqual(collisionID, identity)
        }
    }

    func testSecondPageWithTheSameNameIsKeptApart() throws {
        let root = try PageFixtures.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try PendantPageLedger(rootURL: root)
        let id = PendantPageIdentity(deviceID: "A", sessionID: "1", runID: "1", sequence: 0, pageIndex: 0)
        let first = Data("first".utf8), second = Data("second".utf8)
        _ = try ledger.ingest(first, for: id)
        for _ in 0..<2 {
            XCTAssertThrowsError(try ledger.ingest(second, for: id)) {
                guard case .payloadCollision = $0 as? PendantPageLedgerError else { return XCTFail("\($0)") }
            }
        }
        let files = try conflictingPages(ledger)
        XCTAssertEqual(files.map(\.lastPathComponent), ["\(id.stableKey)-\(PendantPageLedger.sha256Hex(second).prefix(12)).raw"])
        XCTAssertEqual(try Data(contentsOf: files[0]), second)
        XCTAssertEqual(try Data(contentsOf: ledger.rawPageURL(for: id)), first)
        XCTAssertEqual(try PendantPageLedger(rootURL: root).recordCount, 1)

        // A third page with the number, and a copy that was damaged since: each page ends up whole.
        try Data("sec".utf8).write(to: files[0])
        for page in [second, Data("third".utf8)] { XCTAssertThrowsError(try ledger.ingest(page, for: id)) }
        XCTAssertEqual(Set(try conflictingPages(ledger).map { try Data(contentsOf: $0) }), [second, Data("third".utf8)])
    }

    func testASecondPageThatCannotBeKeptGivesTheWriteError() throws {
        let root = try PageFixtures.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try PendantPageLedger(rootURL: root)
        _ = try ledger.ingest(Data("first".utf8), for: pageIdentity())
        let folder = ledger.conflictingPagesFolder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
        XCTAssertThrowsError(try ledger.ingest(Data("second".utf8), for: pageIdentity())) {
            let error = $0 as? PendantConflictNotKept
            XCTAssertEqual(error?.identity, pageIdentity(), "\($0)")
            XCTAssertEqual((error?.writeError as? CocoaError)?.code, .fileWriteNoPermission)
        }
        XCTAssertFalse(try ledger.hasConflictingPages())
    }

    func testTheLogTellsWhichPagesClashedAndDoesNotGrow() throws {
        let root = try PageFixtures.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try PendantPageLedger(rootURL: root)
        let id = PendantPageIdentity(deviceID: "A", sessionID: "21", runID: "31", sequence: 41, pageIndex: 51)
        let first = Data("first".utf8), second = Data("second".utf8)
        _ = try ledger.ingest(first, for: id)
        XCTAssertThrowsError(try ledger.ingest(second, for: id, receivedAt: Date(timeIntervalSince1970: 0)))
        let log = ledger.conflictingPagesFolder.appendingPathComponent(PendantPageLedger.conflictLogName)
        let file = try XCTUnwrap(conflictingPages(ledger).first)
        let line = try String(contentsOf: log, encoding: .utf8)
        for part in ["1970-01-01T00:00:00Z", file.lastPathComponent, "device=A", "session=21", "run=31", "sequence=41", "index=51",
                     "stored=\(PendantPageLedger.sha256Hex(first))", "kept=\(PendantPageLedger.sha256Hex(second))"] {
            XCTAssertTrue(line.contains(part), part)
        }
        XCTAssertEqual(line.filter { $0 == "\n" }.count, 1)

        XCTAssertThrowsError(try PendantPageLedger(rootURL: root).ingest(second, for: id))
        // Also when a person moved the page out and the Pendant sends it again.
        try FileManager.default.removeItem(at: file)
        XCTAssertThrowsError(try ledger.ingest(second, for: id))
        XCTAssertEqual(try conflictingPages(ledger).count, 1)
        XCTAssertEqual(try String(contentsOf: log, encoding: .utf8), line)

        XCTAssertThrowsError(try ledger.ingest(Data("third".utf8), for: id))
        XCTAssertEqual(try String(contentsOf: log, encoding: .utf8).filter { $0 == "\n" }.count, 2)
    }

    /// For example the file of a page that the user deleted, when only its record could be removed.
    func testAPageIsKeptWhenItsNameIsTakenByAFileWithoutARecord() throws {
        let root = try PageFixtures.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try PendantPageLedger(rootURL: root)
        let url = try ledger.rawPageURL(for: pageIdentity())
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let other = Data("another page".utf8), page = Data("the page".utf8)
        try other.write(to: url)
        XCTAssertThrowsError(try ledger.ingest(page, for: pageIdentity())) {
            XCTAssertEqual($0 as? PendantPageLedgerError, .payloadCollision(
                identity: pageIdentity(), existingHash: PendantPageLedger.sha256Hex(other), incomingHash: PendantPageLedger.sha256Hex(page)))
        }
        XCTAssertEqual(try conflictingPages(ledger).map { try Data(contentsOf: $0) }, [page])
        XCTAssertEqual(try Data(contentsOf: url), other)
    }

    /// The record has the hash of the page that arrives, so the arriving page takes the place of the damaged file.
    func testADamagedFileIsRepairedByTheWholePage() throws {
        let root = try PageFixtures.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try PendantPageLedger(rootURL: root)
        let page = Data("the page".utf8), url = try ledger.rawPageURL(for: pageIdentity())
        _ = try ledger.ingest(page, for: pageIdentity())
        try ledger.flush()
        for damaged in ["", "the", "xxx"] {
            try Data(damaged.utf8).write(to: url)
            let changes = ledger.changeCount
            guard case .duplicate = try ledger.ingest(page, for: pageIdentity()) else { return XCTFail("the page was known") }
            XCTAssertEqual(try Data(contentsOf: url), page, damaged)
            XCTAssertGreaterThan(ledger.changeCount, changes, "the import must look again")
        }
        XCTAssertFalse(try ledger.hasConflictingPages())
        // Bytes that are not the beginning of the page are kept: nobody knows what they are.
        let kept = try FileManager.default.contentsOfDirectory(at: root.appendingPathComponent("damaged-pages"), includingPropertiesForKeys: nil)
        XCTAssertEqual(try kept.map { try Data(contentsOf: $0) }, [Data("xxx".utf8)])
    }

    func testARepairedPageIsFlushedAgain() throws {
        final class Files: @unchecked Sendable { var names: [String] = [] }
        let root = try PageFixtures.makeRoot(), files = Files()
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try PendantPageLedger(rootURL: root, journalCompactionThreshold: 5_000,
                                           disk: DiskFlush(handOver: { files.names.append($0.lastPathComponent) }, writeOut: { _ in }))
        let page = Data("the page".utf8), url = try ledger.rawPageURL(for: pageIdentity())
        _ = try ledger.ingest(page, for: pageIdentity())
        try ledger.flush()
        try Data("the".utf8).write(to: url)
        _ = try ledger.ingest(page, for: pageIdentity())
        files.names = []
        try ledger.flush()
        XCTAssertTrue(files.names.contains(url.lastPathComponent))
    }

    /// A read error says nothing about the bytes, so it must not look like two different pages.
    func testAFileThatCannotBeReadIsNotAClash() throws {
        let root = try PageFixtures.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try PendantPageLedger(rootURL: root), url = try ledger.rawPageURL(for: pageIdentity())
        _ = try ledger.ingest(Data("the".utf8), for: pageIdentity())
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        XCTAssertThrowsError(try ledger.ingest(Data("the page".utf8), for: pageIdentity())) {
            XCTAssertNil($0 as? PendantPageLedgerError)
            XCTAssertFalse($0 is PendantConflictNotKept)
        }
        XCTAssertFalse(try ledger.hasConflictingPages())
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        guard case .stored = try ledger.ingest(Data("the page".utf8), for: pageIdentity()) else { return XCTFail("not completed") }
    }

    func testAJournalThatCannotBeReadIsNotAnEmptyOne() throws {
        let root = try PageFixtures.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try PendantPageLedger(rootURL: root).ingest(Data("page".utf8), for: pageIdentity())
        let journal = root.appendingPathComponent("pendant-page-ledger.journal")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: journal.path)
        XCTAssertThrowsError(try PendantPageLedger(rootURL: root))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: journal.path)
        XCTAssertEqual(try PendantPageLedger(rootURL: root).recordCount, 1)
    }

    /// The Pendant sends the page again at every full read. A clash that a person released must not come back.
    func testAReleasedClashStaysReleased() throws {
        let root = try PageFixtures.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try PendantPageLedger(rootURL: root)
        let first = Data("first".utf8), second = Data("second".utf8)
        _ = try ledger.ingest(first, for: pageIdentity())
        XCTAssertEqual(try ledger.releaseConflictingPages(), 0)
        XCTAssertThrowsError(try ledger.ingest(second, for: pageIdentity()))
        XCTAssertEqual(try ledger.releaseConflictingPages(), 1)
        XCTAssertFalse(try ledger.hasConflictingPages())

        let next = try PendantPageLedger(rootURL: root)
        guard case .duplicate(let record) = try next.ingest(second, for: pageIdentity()) else { return XCTFail("clashes again") }
        XCTAssertEqual(record.rawPageHash, PendantPageLedger.sha256Hex(first))
        XCTAssertFalse(try next.hasConflictingPages())
        XCTAssertEqual(try Data(contentsOf: next.rawPageURL(for: pageIdentity())), first)
        // Only that page was released.
        XCTAssertThrowsError(try next.ingest(Data("third".utf8), for: pageIdentity()))
        XCTAssertTrue(try next.hasConflictingPages())
        XCTAssertEqual(try next.releaseConflictingPages(), 1)
        // The released copy is the only one, so without it the page is a clash again.
        for file in try FileManager.default.contentsOfDirectory(at: next.releasedPagesFolder, includingPropertiesForKeys: nil) {
            try Data("damaged".utf8).write(to: file)
        }
        XCTAssertThrowsError(try next.ingest(second, for: pageIdentity()))
        XCTAssertTrue(try next.hasConflictingPages())
    }

    // MARK: A page that a power loss cut off

    private static let whole = Data("the whole page".utf8)

    /// A vault in which the file of `pageIdentity()` has only the first `length` bytes, and no record.
    private func vaultWithACutOffPage(_ length: Int) throws -> (root: URL, page: URL) {
        let root = try PageFixtures.makeRoot()
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let url = try PendantPageLedger(rootURL: root).rawPageURL(for: pageIdentity())
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.whole.prefix(length).write(to: url)
        return (root, url)
    }

    /// The whole page is there once, under its own name, now and after the next start.
    private func expectWhole(_ root: URL, line: UInt = #line) throws {
        let ledger = try PendantPageLedger(rootURL: root)
        XCTAssertEqual(ledger.recordCount, 1, line: line)
        XCTAssertEqual(ledger.record(for: pageIdentity())?.rawPageHash, PendantPageLedger.sha256Hex(Self.whole), line: line)
        XCTAssertEqual(try Data(contentsOf: ledger.rawPageURL(for: pageIdentity())), Self.whole, line: line)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ledger.conflictingPagesFolder.path), line: line)
        guard case .duplicate = try ledger.ingest(Self.whole, for: pageIdentity()) else { return XCTFail("not a duplicate", line: line) }
    }

    func testACutOffPageIsCompletedAndItsOldStateIsGone() throws {
        for length in [0, 3] {
            let (root, _) = try vaultWithACutOffPage(length)
            let ledger = try PendantPageLedger(rootURL: root) // gives the short file a record
            var short = try XCTUnwrap(ledger.record(for: pageIdentity()))
            XCTAssertEqual(short.rawPageHash, PendantPageLedger.sha256Hex(Self.whole.prefix(length)))
            try ledger.markVerified(pageIdentity(), rawPageHash: short.rawPageHash, audioHash: "audio")
            short = try XCTUnwrap(ledger.record(for: pageIdentity()))
            XCTAssertTrue(short.permitsDeviceCleanup)
            let changes = ledger.changeCount

            guard case .stored(let record) = try ledger.ingest(Self.whole, for: pageIdentity()) else { return XCTFail("the import must look again") }
            XCTAssertEqual(record.rawPageHash, PendantPageLedger.sha256Hex(Self.whole))
            XCTAssertEqual(record.state, .received)
            XCTAssertEqual(record.verification, .pending)
            XCTAssertFalse(ledger.permitsDeviceCleanup(for: pageIdentity()))
            XCTAssertFalse(ledger.stillStored([short]))
            XCTAssertGreaterThan(ledger.changeCount, changes)
            try expectWhole(root)
        }
    }

    func testACutOffPageWithoutARecordIsCompleted() throws {
        for length in [0, 3] {
            let (root, page) = try vaultWithACutOffPage(length)
            try FileManager.default.removeItem(at: page)
            let ledger = try PendantPageLedger(rootURL: root)
            try Self.whole.prefix(length).write(to: page) // after the ledger opened, so it has no record
            guard case .stored = try ledger.ingest(Self.whole, for: pageIdentity()) else { return XCTFail("Expected storage") }
            try expectWhole(root)
        }
    }

    /// The file was replaced, and the app stopped before the record was written.
    func testACrashBetweenTheWholeFileAndItsRecordIsRepaired() throws {
        let (root, page) = try vaultWithACutOffPage(3)
        _ = try PendantPageLedger(rootURL: root)
        try Self.whole.write(to: page)
        let ledger = try PendantPageLedger(rootURL: root)
        XCTAssertEqual(ledger.record(for: pageIdentity())?.rawPageHash, PendantPageLedger.sha256Hex(Self.whole.prefix(3)))
        guard case .stored = try ledger.ingest(Self.whole, for: pageIdentity()) else { return XCTFail("Expected storage") }
        try expectWhole(root)
    }

    /// The record must not say "whole" before the drive has the whole file, and a failure must be tried again.
    func testTheWholeFileIsOnTheDriveBeforeItsRecord() throws {
        final class Drive: @unchecked Sendable { var fails = true; var files: [String] = [] }
        let drive = Drive(), (root, page) = try vaultWithACutOffPage(3)
        let disk = DiskFlush(handOver: { drive.files.append($0.lastPathComponent); if drive.fails { throw POSIXError(.EIO) } }, writeOut: { _ in })
        let ledger = try PendantPageLedger(rootURL: root, journalCompactionThreshold: 5_000, disk: disk)
        let short = try XCTUnwrap(ledger.record(for: pageIdentity()))
        XCTAssertThrowsError(try ledger.ingest(Self.whole, for: pageIdentity()))
        XCTAssertEqual(drive.files, [page.lastPathComponent])
        XCTAssertEqual(ledger.record(for: pageIdentity()), short)

        drive.fails = false
        guard case .stored = try ledger.ingest(Self.whole, for: pageIdentity()) else { return XCTFail("Expected storage") }
        drive.files = []
        try ledger.flush()
        XCTAssertTrue(drive.files.contains(page.lastPathComponent), "also part of the flush before freeing")
        try expectWhole(root)
    }

    /// The second record of a page must survive a line that was cut off before it, and the snapshot must not win.
    func testTheRecordOfACompletedPageIsReadAfterACutOffLineAndASnapshot() throws {
        let (root, _) = try vaultWithACutOffPage(3)
        let journal = root.appendingPathComponent("pendant-page-ledger.journal")
        _ = try PendantPageLedger(rootURL: root, journalCompactionThreshold: 1) // the short record is in the snapshot
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
        try Data(#"{"identity":{"deviceID":"dev"#.utf8).write(to: journal)
        _ = try PendantPageLedger(rootURL: root).ingest(Self.whole, for: pageIdentity())
        try expectWhole(root)
    }

    /// The stored bytes are not what the record says, so nobody knows whose beginning they are.
    func testAShortFileThatDoesNotMatchItsRecordStaysAClash() throws {
        let (root, page) = try vaultWithACutOffPage(3)
        let ledger = try PendantPageLedger(rootURL: root)
        try Self.whole.prefix(5).write(to: page)
        XCTAssertThrowsError(try ledger.ingest(Self.whole, for: pageIdentity())) {
            guard case .payloadCollision = $0 as? PendantPageLedgerError else { return XCTFail("\($0)") }
        }
        XCTAssertEqual(try Data(contentsOf: page), Self.whole.prefix(5))
        XCTAssertTrue(try ledger.hasConflictingPages())
    }

    func testTheIDsOfThePagesAreCollectedOnlyAfterAChange() throws {
        let root = try PageFixtures.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try PendantPageLedger(rootURL: root)
        func id(_ device: String) -> PendantPageIdentity { PendantPageIdentity(deviceID: device, sessionID: "1", runID: "1", sequence: 0, pageIndex: 0) }
        for device in ["A", "B"] { _ = try ledger.ingest(Data("x".utf8), for: id(device)) }
        for _ in 0..<5 { XCTAssertEqual(ledger.deviceIDs, ["A", "B"]) }
        XCTAssertEqual(ledger.deviceIDScans, 1)
        try ledger.remove([id("A")])
        XCTAssertEqual(ledger.deviceIDs, ["B"])
    }

    private func conflictingPages(_ ledger: PendantPageLedger) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: ledger.conflictingPagesFolder, includingPropertiesForKeys: nil).filter { $0.pathExtension == "raw" }
    }

    func testVerificationRequiresMatchingRawAndAudioHashBeforeCleanup() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try PendantPageLedger(rootURL: root)
        let identity = pageIdentity()
        _ = try ledger.ingest(Data([9]), for: identity)
        let hash = try XCTUnwrap(ledger.record(for: identity)?.rawPageHash)

        XCTAssertThrowsError(try ledger.markVerified(identity, rawPageHash: "wrong", audioHash: "audio"))
        try ledger.markVerified(identity, rawPageHash: hash, audioHash: "")
        XCTAssertFalse(ledger.permitsDeviceCleanup(for: identity))
        try ledger.markVerified(identity, rawPageHash: hash, audioHash: "audio-sha256")
        XCTAssertTrue(ledger.permitsDeviceCleanup(for: identity))

        let reloaded = try PendantPageLedger(rootURL: root)
        XCTAssertEqual(reloaded.record(for: identity)?.state, .verified)
        XCTAssertTrue(reloaded.permitsDeviceCleanup(for: identity))
    }

    func testRemoveDeletesOnlyTheNamedPagesAndSurvivesReload() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try PendantPageLedger(rootURL: root)
        let keep = PendantPageIdentity(deviceID: "device", sessionID: "session", runID: "run", sequence: 1, pageIndex: 1)
        let drop = PendantPageIdentity(deviceID: "device", sessionID: "session", runID: "run", sequence: 2, pageIndex: 2)
        try ledger.ingest(Data([1]), for: keep)
        try ledger.ingest(Data([2]), for: drop)
        let dropURL = try ledger.rawPageURL(for: drop)

        XCTAssertEqual(try ledger.remove([drop, drop]), 1, "a page already gone counts as nothing removed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dropURL.path))
        XCTAssertNil(ledger.record(for: drop))
        XCTAssertNotNil(ledger.record(for: keep))
        XCTAssertEqual(try PendantPageLedger(rootURL: root).records.map(\.identity), [keep])
    }

    func testRemoveRejectsUnsafeIdentitiesBeforeTouchingAnything() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try PendantPageLedger(rootURL: root)
        let good = PendantPageIdentity(deviceID: "device", sessionID: "session", runID: "run", sequence: 1, pageIndex: 1)
        try ledger.ingest(Data([1]), for: good)
        let unsafe = PendantPageIdentity(deviceID: "..", sessionID: "session", runID: "run", sequence: 1, pageIndex: 1)
        XCTAssertThrowsError(try ledger.remove([good, unsafe]))
        XCTAssertNotNil(ledger.record(for: good))
    }

    /// The names of the folders in a vault depend on this set, so it must never change.
    func testTheAcceptedIdentifiersAreLettersDigitsAndThreeSigns() {
        let accepted = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        var wrong: [UInt32] = []
        for value in UInt32(0)...0x10FFFF {
            guard let scalar = Unicode.Scalar(value) else { continue }
            if PendantPageLedger.isSafeIdentifier("a" + String(scalar)) != accepted.contains(scalar) { wrong.append(value) }
        }
        XCTAssertEqual(wrong, [])
        for name in ["", ".", "..", "a/b", "../a", "a b", "a\u{0}"] { XCTAssertFalse(PendantPageLedger.isSafeIdentifier(name), name) }
        for name in ["...", "12", "0F-a_b.c", "é"] { XCTAssertTrue(PendantPageLedger.isSafeIdentifier(name), name) }
    }

    func testUnsafeIdentityCannotEscapeVault() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try PendantPageLedger(rootURL: root)
        let unsafe = PendantPageIdentity(deviceID: "../outside", sessionID: "session", runID: "run", sequence: 0, pageIndex: 0)

        XCTAssertThrowsError(try ledger.ingest(Data([1]), for: unsafe)) { error in
            XCTAssertEqual(error as? PendantPageLedgerError, .unsafeIdentifier("../outside"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.deletingLastPathComponent().appendingPathComponent("outside").path))
    }

    private func pageIdentity() -> PendantPageIdentity {
        PendantPageIdentity(deviceID: "device-01", sessionID: "session_01", runID: "run.01", sequence: 3, pageIndex: 7)
    }

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("PendantPageLedgerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
}
