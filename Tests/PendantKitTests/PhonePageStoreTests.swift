import Domain
import Foundation
import XCTest
@testable import PendantKit

final class PhonePageStoreTests: XCTestCase {
    private let time: UInt64 = 1_760_000_000_000

    private func page(_ index: Int, bytes: Int = 40) -> BundledPage {
        let data = PageFixtures.flashPage(timestamp: time + UInt64(index) * 1_000, opus: Data(repeating: UInt8(index % 250), count: bytes))
        return BundledPage(name: "5/6/\(index)-\(index + 10).raw", sha256: PendantPageLedger.sha256Hex(data), data: data)
    }

    private func vault(_ folder: URL) -> URL { folder.appendingPathComponent("RawPageVault", isDirectory: true) }

    private func makeStore(_ folder: URL, disk: DiskFlush = .disk) throws -> (PhonePageStore, PendantPageLedger) {
        let ledger = try PendantPageLedger(rootURL: vault(folder), journalCompactionThreshold: 5_000, disk: disk)
        return (try PhonePageStore(ledger: ledger, libraryFolder: folder), ledger)
    }

    func testPagesAreStoredUnderThePendantIDOfTheLibrary() async throws {
        let folder = try PageFixtures.makeRoot()
        _ = try PendantIDStore(folder: folder).resolve(vaultIDs: [], connected: "PENDANT")
        let (store, ledger) = try makeStore(folder)
        let pages = [page(0), page(1)]
        let result = try await store.store(PageBundle.encode(pages))
        XCTAssertEqual(result.newPages, 2)
        XCTAssertEqual(result.answer.pages, pages.map { PageAnswer(name: $0.name, sha256: $0.sha256) })
        XCTAssertEqual(ledger.records.map(\.identity.deviceID), ["PENDANT", "PENDANT"])
        XCTAssertEqual(ledger.records.map(\.state), [.received, .received])
        XCTAssertEqual(try Data(contentsOf: vault(folder).appendingPathComponent("raw-pages/PENDANT/5/6/0-10.raw")), pages[0].data)
    }

    func testANewLibraryKeepsTheIDThatItMade() async throws {
        let folder = try PageFixtures.makeRoot()
        let first = try await makeStore(folder).0.pendantID(), second = try await makeStore(folder).0.pendantID()
        XCTAssertEqual(first, second)
    }

    /// The first real load: the iPhone sends everything again, and the Mac has most of it.
    func testManyPagesAgainChangeNothingAndAreConfirmed() async throws {
        let folder = try PageFixtures.makeRoot()
        let (store, ledger) = try makeStore(folder)
        let pages = (0..<1_600).map { page($0, bytes: 4_000) }
        func send(_ pages: [BundledPage]) async throws -> Int {
            var new = 0, rest = pages[...]
            while !rest.isEmpty {
                let count = PageBundle.count(thatFits: rest.map(\.data.count))
                let result = try await store.store(PageBundle.encode(Array(rest.prefix(count))))
                XCTAssertEqual(result.answer.pages.map(\.sha256), rest.prefix(count).map(\.sha256))
                new += result.newPages
                rest = rest.dropFirst(count)
            }
            return new
        }
        let before = try await send(Array(pages.prefix(1_500)))
        XCTAssertEqual(before, 1_500)
        let changes = ledger.changeCount, start = Date()
        let again = try await send(Array(pages.prefix(1_500)))
        XCTAssertEqual(again, 0)
        XCTAssertEqual(ledger.changeCount, changes, "nothing to import")
        let last = try await send(pages)
        XCTAssertEqual(last, 100)
        XCTAssertEqual(ledger.recordCount, 1_600)
        XCTAssertLessThan(Date().timeIntervalSince(start), 60)
        XCTAssertEqual(try PendantPageLedger(rootURL: vault(folder)).recordCount, 1_600)
    }

    func testABadPageDoesNotStopTheOthers() async throws {
        let (store, ledger) = try makeStore(PageFixtures.makeRoot())
        var wrongHash = page(1), wrongName = page(2)
        wrongHash.data.append(0)
        wrongName.name = "../6/2-12.raw"
        let result = try await store.store(PageBundle.encode([page(0), wrongHash, wrongName, page(3)]))
        XCTAssertEqual(result.answer.pages.map(\.problem), [nil, "badHash", "badName", nil])
        XCTAssertEqual(result.answer.pages.map { $0.sha256 != nil }, [true, false, false, true])
        XCTAssertEqual(ledger.recordCount, 2)
    }

    func testADamagedBundleStoresNothing() async throws {
        let (store, ledger) = try makeStore(PageFixtures.makeRoot())
        let bundle = try PageBundle.encode([page(0), page(1)])
        do { _ = try await store.store(bundle.dropLast()); XCTFail("stored") } catch { XCTAssertEqual(error as? PageBundleError, .damaged) }
        XCTAssertEqual(ledger.recordCount, 0)
    }

    func testAnotherPageWithTheSameNameIsKeptAndNotConfirmed() async throws {
        let (store, ledger) = try makeStore(PageFixtures.makeRoot())
        _ = try await store.store(PageBundle.encode([page(0)]))
        var other = page(1)
        other.name = page(0).name
        let result = try await store.store(PageBundle.encode([other]))
        XCTAssertEqual(result.answer.pages, [PageAnswer(name: other.name, problem: "conflict")])
        XCTAssertTrue(try ledger.hasConflictingPages())
    }

    func testADiskErrorGivesNoConfirmationAndTheNextTryDoes() async throws {
        final class Switch: @unchecked Sendable { var fails = true }
        let isBroken = Switch()
        let disk = DiskFlush(handOver: DiskFlush.disk.handOver, writeOut: { url in
            if isBroken.fails { throw POSIXError(.EIO) }
            try DiskFlush.disk.writeOut(url)
        })
        let (store, _) = try makeStore(PageFixtures.makeRoot(), disk: disk)
        let bundle = try PageBundle.encode([page(0)])
        let failed = try await store.store(bundle)
        XCTAssertEqual(failed.answer.pages, [PageAnswer(name: page(0).name, problem: "notStored")])
        isBroken.fails = false
        let worked = try await store.store(bundle)
        XCTAssertEqual(worked.answer.pages, [PageAnswer(name: page(0).name, sha256: page(0).sha256)])
    }

    func testAnUnreadablePageIsStoredAndNoted() async throws {
        let (store, ledger) = try makeStore(PageFixtures.makeRoot())
        let data = Data([0xff, 0xff, 0xff])
        let result = try await store.store(PageBundle.encode([BundledPage(name: "1/1/0-0.raw", sha256: PendantPageLedger.sha256Hex(data), data: data)]))
        XCTAssertNotNil(result.answer.pages[0].sha256)
        XCTAssertEqual(ledger.records.map(\.state), [.failed])
    }

    func testImportedPagesOnlyGrow() async throws {
        let folder = try PageFixtures.makeRoot()
        let (store, ledger) = try makeStore(folder)
        _ = try await store.store(PageBundle.encode([page(0), page(5)]))
        let none = DeletedEncounterRegistry(fileURL: folder.appendingPathComponent("deleted.json"))
        var imported = ImportedPages(folder: folder)
        XCTAssertEqual(imported.highest, [:])
        imported.add(await store.highestPages(deleted: none))
        XCTAssertEqual(imported.highest, ["5/6": 15])
        try imported.save(in: folder)
        _ = try ledger.remove(ledger.records.map(\.identity))
        imported.add(await store.highestPages(deleted: none))
        XCTAssertEqual(imported, ImportedPages(folder: folder))
    }
}
