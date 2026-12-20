import Domain
import Foundation
import XCTest
@testable import PendantKit

/// How long the Day view reads a large vault. It writes 95,000 pages to a temporary folder, so it runs only when asked:
/// `PENDANT_LARGE_VAULT=1 swift test --filter LargeVaultTests`
final class LargeVaultTests: XCTestCase {
    func testTheTimeToReadThePageStartsOfADay() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PENDANT_LARGE_VAULT"] == "1", "set PENDANT_LARGE_VAULT=1")
        let count = 95_000, inOne = 950, start: UInt64 = 1_700_000_000_000
        let root = try PageFixtures.makeRoot("large-vault")
        defer { try? FileManager.default.removeItem(at: root) }
        // Pages of 1.5 s: 75 packets of 20 ms. Ten minutes without sound after every 950 pages.
        let packets = try PageFixtures.encodedPackets(frameSizes: Array(repeating: 320, count: 75))
        let sound = packets.dropFirst().reduce(Data()) { $0 + PageFixtures.flashPage(timestamp: nil, opus: $1) }
        let ledger = try PendantPageLedger.shared(rootURL: root)
        for n in 0..<count {
            try autoreleasepool {
                let time = start + UInt64(n) * 1_500 + UInt64(n / inOne) * 600_000
                _ = try ledger.ingest(PageFixtures.flashPage(timestamp: time, opus: packets[0]) + sound,
                                      for: PendantPageIdentity(deviceID: "d", sessionID: "1", runID: "1", sequence: n, pageIndex: n))
            }
        }
        func pages(checking: Bool, _ library: [LibraryRecording] = []) -> PendantLibraryPages {
            var pages = PendantLibraryPages(vaultRootURL: root, encounterGapMilliseconds: 120_000,
                                            boundaries: ConversationBoundaries(fileURL: root.appendingPathComponent("b.json")),
                                            deleted: DeletedEncounterRegistry(fileURL: root.appendingPathComponent("d.json")), library: library)
            pages.checksOldFiles = checking
            return pages
        }
        let sessions = try pages(checking: true).pipeline().describeForLibrary().exportedSessions
        XCTAssertEqual(sessions.count, count / inOne)
        let library = sessions.map {
            LibraryRecording(title: "r", source: .pendant(deviceName: "P"), mediaRelativePath: $0.mediaRelativePath, pendantEncounterKey: $0.encounterKey)
        }
        let day = Array(library.suffix(20))
        for checking in [true, false] {
            var times: [Double] = []
            for _ in 0..<5 {
                let before = Date()
                let found = try pages(checking: checking, library).pipeline().stillShown(of: day)
                times.append(Date().timeIntervalSince(before))
                XCTAssertTrue(found.allSatisfy { $0?.stretch.pageStarts?.count == inOne })
            }
            print("LARGE VAULT: \(count) pages, \(day.count) recordings, checksOldFiles \(checking): " + times.map { String(format: "%.2f s", $0) }.joined(separator: ", "))
        }
    }
}
