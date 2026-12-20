import Foundation
import XCTest
@testable import PendantKit

final class PendantMetadataPathTests: XCTestCase {
    private struct Fixture {
        let vault: URL
        let exports: URL
        let ledger: PendantPageLedger
    }

    /// Two encounters (a gap of 10 minutes between them), the first made of two bursts; one page of the second burst fails.
    private func makeFixture() throws -> Fixture {
        let vault = try makeRoot(), exports = try makeRoot()
        let ledger = try PendantPageLedger(rootURL: vault)
        let packets = try encodedPackets(count: 10)
        var packetIndex = 0
        func add(session: String, sequence: Int, timestamp: UInt64) throws {
            let identity = PendantPageIdentity(deviceID: "dev", sessionID: session, runID: "1", sequence: sequence, pageIndex: packetIndex)
            _ = try ledger.ingest(opusPage(timestamp: timestamp, opus: packets[packetIndex]), for: identity)
            packetIndex += 1
        }
        for n in 0..<3 { try add(session: "1", sequence: n, timestamp: 1_700_000_000_000 + UInt64(n) * 20) }
        for n in 0..<2 { try add(session: "2", sequence: n, timestamp: 1_700_000_030_000 + UInt64(n) * 20) }
        for n in 0..<3 { try add(session: "3", sequence: n, timestamp: 1_700_000_900_000 + UInt64(n) * 20) }
        try ledger.markFailed(PendantPageIdentity(deviceID: "dev", sessionID: "3", runID: "1", sequence: 1, pageIndex: 6), reason: "corrupt")
        return Fixture(vault: vault, exports: exports, ledger: ledger)
    }

    func testEncountersAndOffsetsFromStoredFactsMatchThoseFromReadingEveryPage() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.vault); try? FileManager.default.removeItem(at: fixture.exports) }
        let pipeline = try PendantVaultSessionPipeline(ledger: fixture.ledger)
        let full = pipeline.loadAndAssemble().assembly.sessions
        let facts = pipeline.metadataSessions().sessions
        XCTAssertEqual(full.count, 2)
        XCTAssertEqual(facts.count, full.count)
        for (a, b) in zip(full, facts) {
            XCTAssertEqual(a.contributions.map(\.identity), b.contributions.map(\.identity))
            XCTAssertEqual(a.contributions.map(\.timestamp), b.contributions.map(\.timestamp))
            XCTAssertEqual(a.contributions.map(\.sampleCounts), b.contributions.map(\.sampleCounts))
            XCTAssertEqual(a.openingBoundary, b.openingBoundary)
            XCTAssertEqual(a.closingBoundary, b.closingBoundary)
            XCTAssertEqual(PendantVaultSessionPipeline.audioOffsets(of: a), PendantVaultSessionPipeline.audioOffsets(of: b))
            XCTAssertEqual(PendantVaultSessionPipeline.pageKeys(for: a), PendantVaultSessionPipeline.pageKeys(for: b))
            XCTAssertEqual(PendantVaultSessionPipeline.encounterKey(for: a), PendantVaultSessionPipeline.encounterKey(for: b))
        }
    }

    func testAnUnchangedVaultReadsNoRawPageAndANewPageReadsOnlyItself() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.vault); try? FileManager.default.removeItem(at: fixture.exports) }
        let pipeline = try PendantVaultSessionPipeline(ledger: fixture.ledger)

        let before = PendantPageIndex.rawReadCount
        let first = pipeline.describeForLibrary()
        XCTAssertEqual(first.exportedSessions.count, 2)
        XCTAssertGreaterThan(PendantPageIndex.rawReadCount, before, "a new vault is read")

        let settled = PendantPageIndex.rawReadCount
        let second = pipeline.describeForLibrary()
        XCTAssertEqual(PendantPageIndex.rawReadCount, settled, "nothing is read when nothing changed")
        XCTAssertEqual(second.exportedSessions.map(\.archiveID), first.exportedSessions.map(\.archiveID))
        XCTAssertEqual(second.exportedSessions.map(\.pageOffsets), first.exportedSessions.map(\.pageOffsets))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.exports.path), [], "describing the vault decodes nothing")
        _ = pipeline.pageAudioOffsets(forEncounterKey: first.exportedSessions[0].encounterKey)
        _ = pipeline.allEncounterPageOffsets()
        XCTAssertEqual(PendantPageIndex.rawReadCount, settled, "offsets come from the stored facts too")

        // The pendant adds a page to the second encounter: its page is read once for the index, and the export reads
        // the grown encounter's pages when the audio is first asked for; the first encounter is not read at all.
        let packet = try encodedPackets(count: 1)[0]
        let identity = PendantPageIdentity(deviceID: "dev", sessionID: "3", runID: "1", sequence: 3, pageIndex: 99)
        _ = try fixture.ledger.ingest(opusPage(timestamp: 1_700_000_900_080, opus: packet), for: identity)
        let grown = pipeline.describeForLibrary()
        XCTAssertEqual(PendantPageIndex.rawReadCount - settled, 1, "only the new page is read to describe the vault")
        XCTAssertEqual(grown.exportedSessions[0].archiveID, first.exportedSessions[0].archiveID)
        XCTAssertNotEqual(grown.exportedSessions[1].archiveID, first.exportedSessions[1].archiveID)

        let built = try pipeline.exportEncounter(archiveID: grown.exportedSessions[1].archiveID, wavRootURL: fixture.exports)
        XCTAssertEqual(PendantPageIndex.rawReadCount - settled, 1 + 3, "the grown encounter's three usable pages for the export")
        XCTAssertEqual(try pipeline.exportEncounter(archiveID: grown.exportedSessions[1].archiveID, wavRootURL: fixture.exports), built)
        XCTAssertEqual(PendantPageIndex.rawReadCount - settled, 1 + 3, "a second ask finds the audio already made")
        let original = first.exportedSessions[1]
        let earlier = try pipeline.exportEncounter(archiveID: original.archiveID, wavRootURL: fixture.exports, encounterKey: original.encounterKey)
        XCTAssertEqual(earlier.manifest.sessionID, original.archiveID)
        XCTAssertLessThan(earlier.manifest.wavByteCount, built.manifest.wavByteCount)
        XCTAssertThrowsError(try pipeline.exportEncounter(archiveID: "pendant-nope", wavRootURL: fixture.exports, encounterKey: original.encounterKey))
        XCTAssertThrowsError(try pipeline.exportEncounter(archiveID: "pendant-nope", wavRootURL: fixture.exports)) {
            XCTAssertEqual($0 as? DecodedSessionExporterError, .unknownSession("pendant-nope"))
        }
    }

    /// A power loss cut off the third page. When the Pendant sends it again, the recording gets its sound.
    func testARecordingIsBuiltAgainWhenACutOffPageIsCompleted() throws {
        let vault = try makeRoot(), exports = try makeRoot()
        defer { for folder in [vault, exports] { try? FileManager.default.removeItem(at: folder) } }
        let packets = try encodedPackets(count: 3)
        func id(_ n: Int) -> PendantPageIdentity { PendantPageIdentity(deviceID: "dev", sessionID: "1", runID: "1", sequence: n, pageIndex: n) }
        func page(_ n: Int) -> Data { opusPage(timestamp: 1_700_000_000_000 + UInt64(n) * 20, opus: packets[n]) }
        let first = try PendantPageLedger(rootURL: vault)
        for n in 0..<2 { _ = try first.ingest(page(n), for: id(n)) }
        try page(2).prefix(page(2).count / 2).write(to: first.rawPageURL(for: id(2)))

        let ledger = try PendantPageLedger(rootURL: vault)
        let pipeline = try PendantVaultSessionPipeline(ledger: ledger)
        let before = try XCTUnwrap(pipeline.describeForLibrary().exportedSessions.first)
        let short = try pipeline.exportEncounter(archiveID: before.archiveID, wavRootURL: exports)
        _ = try ledger.ingest(page(2), for: id(2))
        let after = try XCTUnwrap(pipeline.describeForLibrary().exportedSessions.first)
        XCTAssertEqual(after.encounterKey, before.encounterKey, "the same recording")
        XCTAssertNotEqual(after.archiveID, before.archiveID, "with other audio")
        let whole = try pipeline.exportEncounter(archiveID: after.archiveID, wavRootURL: exports)
        XCTAssertGreaterThan(whole.manifest.wavByteCount, short.manifest.wavByteCount)
    }

    func testFirstAudioTimestampIsTheFirstPageWithAudioNotTheEarliestPage() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try PendantPageLedger(rootURL: root)
        let packets = try PageFixtures.encodedPackets(frameSizes: [320, 320])
        func id(_ n: Int) -> PendantPageIdentity { PendantPageIdentity(deviceID: "dev", sessionID: "1", runID: "1", sequence: n, pageIndex: n) }
        let base: UInt64 = 1_700_000_000_000
        _ = try ledger.ingest(PageFixtures.silentPage(timestamp: base), for: id(0))
        _ = try ledger.ingest(PageFixtures.silentPage(timestamp: base + 1_000), for: id(1))
        _ = try ledger.ingest(PageFixtures.flashPage(timestamp: base + 90_000, opus: packets[0]), for: id(2))
        _ = try ledger.ingest(PageFixtures.flashPage(timestamp: base + 90_020, opus: packets[1]), for: id(3))
        let report = try PendantVaultSessionPipeline(ledger: ledger).describeForLibrary()
        let session = try XCTUnwrap(report.exportedSessions.first)
        XCTAssertEqual(report.exportedSessions.count, 1)
        XCTAssertEqual(session.firstAudioTimestampMilliseconds, base + 90_000)
        XCTAssertEqual(session.earliestTimestampMilliseconds, base, "the app finds existing recordings by this, so it does not change")
        XCTAssertEqual(session.pageOffsets.first?.timestampMilliseconds, base + 90_000)
    }

    func testFirstAudioTimestampIsNilWhenTheFirstAudioPageHasNoTime() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try PendantPageLedger(rootURL: root)
        let packets = try PageFixtures.encodedPackets(frameSizes: [320, 320])
        func id(_ n: Int) -> PendantPageIdentity { PendantPageIdentity(deviceID: "dev", sessionID: "1", runID: "1", sequence: n, pageIndex: n) }
        let base: UInt64 = 1_700_000_000_000
        _ = try ledger.ingest(PageFixtures.flashPage(timestamp: nil, opus: packets[0]), for: id(0))
        _ = try ledger.ingest(PageFixtures.flashPage(timestamp: base + 20, opus: packets[1]), for: id(1))
        let session = try XCTUnwrap(PendantVaultSessionPipeline(ledger: ledger).describeForLibrary().exportedSessions.first)
        XCTAssertNil(session.firstAudioTimestampMilliseconds, "a later page's time is not taken")
        XCTAssertEqual(session.earliestTimestampMilliseconds, base + 20)
    }

    func testAPageStampedInTheFutureKeepsItsPlaceButNotItsTime() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try PendantPageLedger(rootURL: root)
        let packets = try encodedPackets(count: 3)
        func id(_ n: Int) -> PendantPageIdentity { PendantPageIdentity(deviceID: "dev", sessionID: "1", runID: "1", sequence: n, pageIndex: n) }
        let now = UInt64(Date().timeIntervalSince1970 * 1_000)
        _ = try ledger.ingest(opusPage(timestamp: now - 5_000, opus: packets[0]), for: id(0))
        _ = try ledger.ingest(opusPage(timestamp: now + 6 * 3_600_000, opus: packets[1]), for: id(1)) // the pendant's clock is six hours ahead
        _ = try ledger.ingest(opusPage(timestamp: now - 3_000, opus: packets[2]), for: id(2))
        let session = try XCTUnwrap(PendantVaultSessionPipeline(ledger: ledger).metadataSessions().sessions.first)
        XCTAssertEqual(session.contributions.count, 3)
        XCTAssertEqual(session.contributions.map { $0.timestamp != nil }, [true, false, true])
    }

    func testContiguousPagesHaveTimestampsOneAudioLengthApart() throws {
        // The page timestamp is where the page's audio starts: each page begins when the one before it ended.
        let root = try makeRoot(), exports = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: exports) }
        let ledger = try PendantPageLedger(rootURL: root)
        let sizes = [320, 640, 160, 960] // 20, 40, 10 and 60 ms
        let packets = try PageFixtures.encodedPackets(frameSizes: sizes)
        var time: UInt64 = 1_700_000_000_000
        for (n, size) in sizes.enumerated() {
            let identity = PendantPageIdentity(deviceID: "dev", sessionID: "1", runID: "1", sequence: n, pageIndex: n)
            _ = try ledger.ingest(PageFixtures.flashPage(timestamp: time, opus: packets[n]), for: identity)
            time += UInt64(size / 16)
        }
        let offsets = try XCTUnwrap(PendantVaultSessionPipeline(ledger: ledger).allEncounterPageOffsets().first).offsets
        XCTAssertEqual(offsets.count, 4)
        for (a, b) in zip(offsets, offsets.dropFirst()) {
            let clock = Double(try XCTUnwrap(b.timestampMilliseconds) - XCTUnwrap(a.timestampMilliseconds)) / 1_000
            XCTAssertEqual(clock, b.startSeconds - a.startSeconds, accuracy: 0.0005, "clock distance equals the audio length of the earlier page")
        }
    }

    func testAPageChangedOnDiskIsLeftOutAloneAndReported() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.vault); try? FileManager.default.removeItem(at: fixture.exports) }
        let pipeline = try PendantVaultSessionPipeline(ledger: fixture.ledger)
        _ = pipeline.describeForLibrary()

        let victim = PendantPageIdentity(deviceID: "dev", sessionID: "1", runID: "1", sequence: 1, pageIndex: 1)
        try Data("tampered, and of another size".utf8).write(to: try fixture.ledger.rawPageURL(for: victim))
        let report = pipeline.describeForLibrary()
        XCTAssertTrue(report.failedPages.contains { if case .rawPageHashMismatch(let identity, _, _) = $0 { return identity == victim } else { return false } })
        let first = try XCTUnwrap(report.exportedSessions.first)
        XCTAssertEqual(first.pageOffsets.count, 4, "the other pages of the encounter are kept")
        XCTAssertEqual(first.lostPages, 1)
    }

    private func makeRoot() throws -> URL { try PageFixtures.makeRoot("MetadataPath") }
    private func encodedPackets(count: Int) throws -> [Data] { try PageFixtures.encodedPackets(frameSizes: Array(repeating: 320, count: count)) }
    private func opusPage(timestamp: UInt64, opus: Data) -> Data { PageFixtures.flashPage(timestamp: timestamp, opus: opus) }
}
