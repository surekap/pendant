import Foundation
import XCTest
@testable import PendantKit

final class UnownedPagesTests: XCTestCase {
    private let old = Date().addingTimeInterval(-3 * 86_400)
    private let base: UInt64 = 1_700_000_000_000

    private func identity(_ session: String, _ n: Int, _ index: Int) -> PendantPageIdentity {
        PendantPageIdentity(deviceID: "dev", sessionID: session, runID: "1", sequence: n, pageIndex: index)
    }

    /// Session "a": three pages with sound. "b": one silent page long ago. "c": one silent page just now.
    private func makeVault() throws -> (vault: URL, wavs: URL, ledger: PendantPageLedger, pipeline: PendantVaultSessionPipeline) {
        let vault = try PageFixtures.makeRoot(), wavs = try PageFixtures.makeRoot()
        let ledger = try PendantPageLedger(rootURL: vault)
        let packets = try PageFixtures.encodedPackets(frameSizes: [960, 960, 960])
        for n in 0..<3 {
            _ = try ledger.ingest(PageFixtures.flashPage(timestamp: base + UInt64(n) * 20, opus: packets[n]), for: identity("a", n, n), receivedAt: old)
        }
        _ = try ledger.ingest(PageFixtures.silentPage(timestamp: base + 600_000), for: identity("b", 0, 3), receivedAt: old)
        _ = try ledger.ingest(PageFixtures.silentPage(timestamp: base + 1_200_000), for: identity("c", 0, 4), receivedAt: Date())
        return (vault, wavs, ledger, try PendantVaultSessionPipeline(ledger: ledger))
    }

    func testSilentPagesStayOnTheMac() throws {
        let v = try makeVault()
        defer { try? FileManager.default.removeItem(at: v.vault); try? FileManager.default.removeItem(at: v.wavs) }
        XCTAssertEqual(v.pipeline.describeForLibrary().skippedEmptySessions.count, 2)
        let removed = try v.pipeline.removePagesOfDeletedRecordings(deletedKeys: [], receivedBefore: Date())
        XCTAssertEqual(removed, 0)
        XCTAssertNotNil(v.ledger.record(for: identity("b", 0, 3)))
        XCTAssertNotNil(v.ledger.record(for: identity("c", 0, 4)))
        XCTAssertEqual((0..<3).compactMap { v.ledger.record(for: identity("a", $0, $0)) }.count, 3)
    }

    func testPagesOfARecentlyReceivedDeletedRecordingWaitForTheCutoff() throws {
        let v = try makeVault()
        defer { try? FileManager.default.removeItem(at: v.vault); try? FileManager.default.removeItem(at: v.wavs) }
        let key = PendantVaultSessionPipeline.pageKey(for: identity("a", 0, 0))
        let removed = try v.pipeline.removePagesOfDeletedRecordings(deletedKeys: [key], receivedBefore: Date().addingTimeInterval(-10 * 86_400))
        XCTAssertEqual(removed, 0)
        XCTAssertNotNil(v.ledger.record(for: identity("a", 0, 0)))
    }

    func testPagesOfADeletedRecordingAreRemovedToo() throws {
        let v = try makeVault()
        defer { try? FileManager.default.removeItem(at: v.vault); try? FileManager.default.removeItem(at: v.wavs) }
        let key = PendantVaultSessionPipeline.pageKey(for: identity("a", 0, 0))
        let removed = try v.pipeline.removePagesOfDeletedRecordings(deletedKeys: [key], receivedBefore: Date())
        XCTAssertEqual(removed, 3)
        XCTAssertNil(v.ledger.record(for: identity("a", 1, 1)))
        XCTAssertNotNil(v.ledger.record(for: identity("b", 0, 3)), "silent pages are never removed")
    }
}
