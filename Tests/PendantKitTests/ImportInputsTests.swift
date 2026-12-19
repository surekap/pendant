import Domain
import Foundation
import XCTest
@testable import PendantKit

final class ImportInputsTests: XCTestCase {
    private var root: URL!
    override func setUpWithError() throws { root = try PageFixtures.makeRoot("inputs") }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func id(_ n: Int) -> PendantPageIdentity { PendantPageIdentity(deviceID: "d", sessionID: "1", runID: "1", sequence: n, pageIndex: n) }

    func testOnlyARealChangeStartsAnImport() throws {
        var pages = PendantLibraryPages(
            vaultRootURL: root, encounterGapMilliseconds: 120_000,
            boundaries: ConversationBoundaries(fileURL: root.appendingPathComponent("b.json")),
            deleted: DeletedEncounterRegistry(fileURL: root.appendingPathComponent("d.json")),
            library: [LibraryRecording(title: "a", source: .pendant(deviceName: "P"), mediaRelativePath: "x", pendantEncounterKey: "k")])
        let ledger = try PendantPageLedger.shared(rootURL: root)
        func inputs() throws -> ImportInputs { ImportInputs(pages, vaultChanges: try pages.vaultChangeCount()) }
        _ = try ledger.ingest(Data("0".utf8), for: id(0))
        let first = try inputs()

        // The same page again, an unreadable page that was noted before, and edits by the user change nothing.
        _ = try ledger.ingest(Data("0".utf8), for: id(0))
        pages.library[0].notes = "note"
        XCTAssertEqual(try inputs(), first)

        _ = try ledger.ingest(Data("1".utf8), for: id(1))
        let second = try inputs()
        XCTAssertNotEqual(second, first)
        try ledger.markFailed(id(1), reason: "damaged")
        let third = try inputs()
        XCTAssertNotEqual(third, second)
        try ledger.markFailed(id(1), reason: "damaged")
        XCTAssertEqual(try inputs(), third)

        var changed = PendantLibraryPages(vaultRootURL: root, encounterGapMilliseconds: 60_000, boundaries: pages.boundaries, deleted: pages.deleted, library: pages.library)
        XCTAssertNotEqual(ImportInputs(changed, vaultChanges: try pages.vaultChangeCount()), third, "the gap")
        changed = pages
        try changed.boundaries.split(at: ["k"])
        XCTAssertNotEqual(ImportInputs(changed, vaultChanges: try pages.vaultChangeCount()), third, "a cut")
        changed = pages
        try changed.deleted.insert([DeletedPage(identity: id(0), time: 1)])
        XCTAssertNotEqual(ImportInputs(changed, vaultChanges: try pages.vaultChangeCount()), third, "a deleted page")
        changed = pages
        changed.library = []
        XCTAssertNotEqual(ImportInputs(changed, vaultChanges: try pages.vaultChangeCount()), third, "a recording that went")
    }

    func testAPageWhoseFileCouldNotBeReadOnceIsReadAgain() throws {
        let packets = try PageFixtures.encodedPackets(frameSizes: [320, 320])
        let ledger = try PendantPageLedger.shared(rootURL: root)
        for n in 0..<2 { _ = try ledger.ingest(PageFixtures.flashPage(timestamp: 1_700_000_000_000 + UInt64(n) * 1_000, opus: packets[n]), for: id(n)) }
        func report(checking: Bool = true) throws -> PendantLibrarySyncReport { try PendantVaultSessionPipeline(vaultRootURL: root, checksOldFiles: checking).describeForLibrary() }
        let file = try ledger.rawPageURL(for: id(1)).path
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file) }
        let before = ledger.changeCount
        XCTAssertEqual(try report().failedPages, [.rawPageUnavailable(id(1))])
        XCTAssertGreaterThan(ledger.changeCount, before, "the next sync must not skip the import")
        // The size and the date of the file are the same.
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file)
        XCTAssertEqual(try report(checking: false).exportedSessions.first?.pageKeys.count, 2)

        // What an older version saved about such a page.
        let index = root.appendingPathComponent("page-index.json")
        var document = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: index)) as? [String: Any])
        var entries = try XCTUnwrap(document["entries"] as? [String: [String: Any]])
        entries[id(1).stableKey]?["problem"] = "parse:file unreadable"
        document["entries"] = entries
        try JSONSerialization.data(withJSONObject: document).write(to: index)
        for checking in [false, true] { XCTAssertEqual(try report(checking: checking).exportedSessions.first?.pageKeys.count, 2) }
    }

    func testAPageThatTurnsOutToBeUnreadableStartsAnImport() throws {
        let packets = try PageFixtures.encodedPackets(frameSizes: [320, 320])
        let ledger = try PendantPageLedger.shared(rootURL: root)
        for n in 0..<2 { _ = try ledger.ingest(PageFixtures.flashPage(timestamp: 1_700_000_000_000 + UInt64(n) * 1_000, opus: packets[n]), for: id(n)) }
        let pipeline = try PendantVaultSessionPipeline(vaultRootURL: root, checksOldFiles: false)
        let archive = try XCTUnwrap(pipeline.describeForLibrary().exportedSessions.first?.archiveID)
        try Data("damaged".utf8).write(to: ledger.rawPageURL(for: id(1)))
        let before = ledger.changeCount
        XCTAssertThrowsError(try pipeline.exportEncounter(archiveID: archive, wavRootURL: root.appendingPathComponent("wav")))
        XCTAssertGreaterThan(ledger.changeCount, before)
        XCTAssertEqual(pipeline.describeForLibrary().failedPages.count, 1)
    }

    func testOldRawFilesAreLookedAtOnlyWhenAsked() throws {
        let packets = try PageFixtures.encodedPackets(frameSizes: [320, 320])
        let ledger = try PendantPageLedger.shared(rootURL: root)
        for n in 0..<2 { _ = try ledger.ingest(PageFixtures.flashPage(timestamp: 1_700_000_000_000 + UInt64(n) * 1_000, opus: packets[n]), for: id(n)) }
        func keys(checking: Bool) throws -> Int {
            try PendantVaultSessionPipeline(vaultRootURL: root, checksOldFiles: checking).describeForLibrary().exportedSessions.first?.pageKeys.count ?? 0
        }
        XCTAssertEqual(try keys(checking: true), 2)
        try FileManager.default.removeItem(at: ledger.rawPageURL(for: id(1)))
        XCTAssertEqual(try keys(checking: false), 2, "the file was not looked at")
        XCTAssertEqual(try keys(checking: true), 1)
    }

    @MainActor
    func testAFailedStartOfTheVaultIsTriedAgainAndOnlyOneRunsAtATime() async {
        struct Failure: Error {}
        let tries = Tries()
        let opener = VaultOpener<Int> {
            XCTAssertFalse(Thread.isMainThread)
            let count = tries.next()
            if count == 1 { throw Failure() }
            return count
        }
        var now = await opener.current()
        XCTAssertNil(now, "asking for the vault does not start it")
        async let one = opener.open()
        async let two = opener.open()
        let both = await [one, two]
        XCTAssertEqual(both, [nil, nil])
        XCTAssertEqual(tries.count, 1)
        now = await opener.open()
        XCTAssertEqual(now, 2)
        now = await opener.open()
        XCTAssertEqual(now, 2)
    }

    private final class Tries: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var count: Int { lock.withLock { value } }
        func next() -> Int { lock.withLock { value += 1; return value } }
    }
}
