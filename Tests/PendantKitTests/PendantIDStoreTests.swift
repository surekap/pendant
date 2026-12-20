import Foundation
import XCTest
@testable import PendantKit

final class PendantIDStoreTests: XCTestCase {
    func testEmptyVaultTakesTheConnectedIDAndKeepsIt() throws {
        let store = PendantIDStore(folder: try makeFolder())
        XCTAssertNil(try store.saved())
        XCTAssertEqual(try store.resolve(vaultIDs: [], connected: "A"), "A")
        XCTAssertEqual(try store.resolve(vaultIDs: [], connected: "B"), "A")
    }

    func testExistingVaultKeepsItsID() throws {
        let store = PendantIDStore(folder: try makeFolder())
        XCTAssertEqual(try store.resolve(vaultIDs: ["OLD"], connected: "NEW"), "OLD")
        XCTAssertEqual(try store.saved(), "OLD")
    }

    func testSeveralIDsAreNotGuessed() throws {
        let store = PendantIDStore(folder: try makeFolder())
        XCTAssertThrowsError(try store.resolve(vaultIDs: ["A", "B"], connected: "A")) {
            XCTAssertEqual($0 as? PendantIDError, .severalPendants(2))
        }
        XCTAssertNil(try store.saved())
    }

    func testASavedIDSettlesAVaultWithSeveralIDs() throws {
        let store = PendantIDStore(folder: try makeFolder())
        _ = try store.resolve(vaultIDs: ["A"], connected: "A")
        XCTAssertEqual(try store.resolve(vaultIDs: ["A", "B"], connected: "B"), "A")
    }

    func testDamagedFileStopsAndStays() throws {
        let folder = try makeFolder()
        let file = folder.appendingPathComponent(PendantIDStore.fileName)
        try Data("broken".utf8).write(to: file)
        XCTAssertThrowsError(try PendantIDStore(folder: folder).resolve(vaultIDs: ["A"], connected: "A")) {
            XCTAssertEqual($0 as? PendantIDError, .unreadableFile)
        }
        XCTAssertEqual(try Data(contentsOf: file), Data("broken".utf8))
    }

    func testAFileThatCannotBeUsedIsUnreadable() throws {
        let folder = try makeFolder()
        let file = folder.appendingPathComponent(PendantIDStore.fileName)
        let store = PendantIDStore(folder: folder)
        for content in [
            "", "{}", #"{"version":1}"#, #"{"pendantID":"A"}"#,
            #"{"version":1,"pendantID":""}"#, #"{"version":2,"pendantID":"A"}"#,
            #"{"version":1,"pendantID":"../A"}"#, #"{"version":1,"pendantID":".."}"#, #"{"version":1,"pendantID":"A B"}"#
        ] {
            try Data(content.utf8).write(to: file)
            XCTAssertThrowsError(try store.saved(), content) { XCTAssertEqual($0 as? PendantIDError, .unreadableFile, content) }
        }
        // Something is there that is not a readable file: not the same as no file.
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        XCTAssertThrowsError(try store.saved()) { XCTAssertEqual($0 as? PendantIDError, .unreadableFile) }
    }

    func testTheFileHasTheAgreedContent() throws {
        let folder = try makeFolder()
        _ = try PendantIDStore(folder: folder).resolve(vaultIDs: [], connected: "A-1")
        let data = try Data(contentsOf: folder.appendingPathComponent("pendant-id.json"))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["version"] as? Int, 1)
        XCTAssertEqual(object["pendantID"] as? String, "A-1")
        XCTAssertEqual(object.count, 2)
    }

    /// A saved ID that cannot be read back would stop every later sync.
    func testAnUnsafeConnectedIDIsNotSaved() throws {
        let store = PendantIDStore(folder: try makeFolder())
        XCTAssertThrowsError(try store.resolve(vaultIDs: [], connected: "../A"))
        XCTAssertNil(try store.saved())
    }

    func testAnIDThatCannotBeSavedIsNotUsed() throws {
        let folder = try makeFolder()
        let blocker = folder.appendingPathComponent("not-a-folder")
        try Data().write(to: blocker)
        XCTAssertThrowsError(try PendantIDStore(folder: blocker).resolve(vaultIDs: [], connected: "A"))
    }

    func testASavedIDThatNoPageHasStops() throws {
        let folder = try makeFolder()
        let store = PendantIDStore(folder: folder)
        _ = try store.resolve(vaultIDs: [], connected: "TYPO")
        XCTAssertThrowsError(try store.resolve(vaultIDs: ["A", "B"], connected: "A")) {
            XCTAssertEqual($0 as? PendantIDError, .savedIDNotInLibrary("TYPO"))
            XCTAssertTrue("\($0)".contains("TYPO"))
            XCTAssertTrue("\($0)".contains(PendantIDStore.fileName))
        }
        XCTAssertEqual(try store.saved(), "TYPO")
        XCTAssertEqual(try store.resolve(vaultIDs: [], connected: "A"), "TYPO", "an empty vault says nothing")
        // The pages of this ID were all deleted: it is no mistake, and they must stay deleted.
        try delete(["TYPO"], in: folder)
        XCTAssertEqual(try store.resolve(vaultIDs: ["A"], connected: "A"), "TYPO")
    }

    func testAMistypedIDDoesNotMakeEachPageScanTheRecords() async throws {
        let folder = try makeFolder()
        _ = try await PendantPageIngestor(rootURL: vault(folder)).ingest(PendantStorageBufferTests.makePendantAllMessage(), deviceID: "A")
        try Data(#"{"version":1,"pendantID":"TYPO"}"#.utf8).write(to: folder.appendingPathComponent(PendantIDStore.fileName))
        let ingestor = try ingestor(folder)
        for index in UInt64(10)...14 {
            do {
                _ = try await ingestor.ingest(PendantStorageBufferTests.makePendantAllMessage(sequence: index, pageIndex: index), deviceID: "A")
                XCTFail("Expected an error")
            } catch {
                XCTAssertEqual(error as? PendantIDError, .savedIDNotInLibrary("TYPO"))
            }
        }
        let ledger = try PendantPageLedger.shared(rootURL: vault(folder))
        XCTAssertEqual(ledger.recordCount, 1)
        XCTAssertEqual(ledger.deviceIDScans, 1)
    }

    func testTheMessageForADamagedListNamesTheFile() {
        XCTAssertTrue(PendantIDError.unreadableDeletedPages.description.contains("deleted-pendant-encounters.json"))
    }

    func testTheMessageForSeveralPendantsSaysWhatToDo() {
        let text = PendantIDError.severalPendants(2).description
        for part in ["2 different", PendantIDStore.fileName, #"{"version":1,"pendantID":"<ID>"}"#, "RawPageVault/raw-pages",
                     "Nothing stored is lost", "nothing is erased from the Pendant"] {
            XCTAssertTrue(text.contains(part), part)
        }
    }

    // MARK: With the list of deleted pages

    /// Every page was deleted, and the Pendant still holds them. Under a new ID they would come back as new pages.
    func testAnEmptyVaultTakesTheIDOfTheDeletedPages() async throws {
        let folder = try makeFolder()
        let message = PendantStorageBufferTests.makePendantAllMessage()
        let old = try PendantPageIngestor(rootURL: vault(folder))
        _ = try await old.ingest(message, deviceID: "OLD")
        let ledger = try PendantPageLedger.shared(rootURL: vault(folder))
        let record = try XCTUnwrap(ledger.records.first)
        var deleted = DeletedEncounterRegistry(fileURL: deletedList(folder))
        try deleted.insert([DeletedPage(identity: record.identity, time: 5, rawPageHash: record.rawPageHash)])
        try ledger.remove([record.identity])

        let again = try await ingestor(folder).ingest(message, deviceID: "NEW")
        guard case .stored(let returned)? = again?.result else { return XCTFail("Expected storage") }
        XCTAssertTrue(deleted.contains(returned.identity, rawPageHash: returned.rawPageHash))
    }

    func testStoredPagesComeBeforeDeletedOnes() throws {
        let folder = try makeFolder()
        try delete(["OLD", "OLDER"], in: folder)
        XCTAssertEqual(try PendantIDStore(folder: folder).resolve(vaultIDs: ["A"], connected: "B"), "A")
    }

    func testSeveralIDsOfDeletedPagesAreNotGuessed() throws {
        let folder = try makeFolder()
        try delete(["A", "B"], in: folder)
        let store = PendantIDStore(folder: folder)
        XCTAssertThrowsError(try store.resolve(vaultIDs: [], connected: "A")) {
            XCTAssertEqual($0 as? PendantIDError, .severalPendants(2))
        }
        XCTAssertNil(try store.saved())
    }

    /// The library moves a damaged list away and reports it. This only reads, so that the report is not lost.
    func testADamagedListOfDeletedPagesStopsAndStays() throws {
        let folder = try makeFolder()
        let store = PendantIDStore(folder: folder)
        let wrongBurst = #"{"version":2,"keys":[],"bursts":[{"device":"d","session":"s","run":"r","pages":[[0]]}]}"#
        for content in ["broken", wrongBurst] {
            try Data(content.utf8).write(to: deletedList(folder))
            XCTAssertThrowsError(try store.resolve(vaultIDs: [], connected: "A")) {
                XCTAssertEqual($0 as? PendantIDError, .unreadableDeletedPages)
            }
            XCTAssertEqual(try Data(contentsOf: deletedList(folder)), Data(content.utf8))
            XCTAssertNil(try store.saved())
        }
    }

    /// The oldest format has only hashes, which do not tell the ID.
    func testAListWithoutIDsLeavesTheConnectedID() throws {
        let folder = try makeFolder()
        try Data(#"["encounter-0123456789ab"]"#.utf8).write(to: deletedList(folder))
        XCTAssertEqual(try PendantIDStore(folder: folder).resolve(vaultIDs: [], connected: "A"), "A")
    }

    // MARK: In the ingestor

    func testSamePageFromANewPairingIsADuplicate() async throws {
        let folder = try makeFolder()
        let message = PendantStorageBufferTests.makePendantAllMessage()
        let first = try await ingestor(folder).ingest(message, deviceID: "A")
        guard case .stored? = first?.result else { return XCTFail("Expected storage") }

        let reopened = try ingestor(folder)
        let second = try await reopened.ingest(message, deviceID: "B")
        guard case .duplicate(let record)? = second?.result else { return XCTFail("Expected a duplicate") }
        XCTAssertEqual(record.identity.deviceID, "A")
        let count = await reopened.recordCount()
        XCTAssertEqual(count, 1)
    }

    /// The vault of an earlier version has no ID file.
    func testAVaultWithoutAnIDFileKeepsItsNames() async throws {
        let folder = try makeFolder()
        let message = PendantStorageBufferTests.makePendantAllMessage()
        _ = try await PendantPageIngestor(rootURL: vault(folder)).ingest(message, deviceID: "OLD")
        let second = try await ingestor(folder).ingest(message, deviceID: "NEW")
        guard case .duplicate(let record)? = second?.result else { return XCTFail("Expected a duplicate") }
        XCTAssertEqual(record.identity.deviceID, "OLD")
    }

    /// A page file without a record gets one when the ledger opens, and its ID counts too.
    func testAnOrphanedPageGivesItsID() async throws {
        let folder = try makeFolder()
        let run = vault(folder).appendingPathComponent("raw-pages/OLD/2/3", isDirectory: true)
        try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true)
        try Data([0x08, 0x64]).write(to: run.appendingPathComponent("4-5.raw"))
        let id = try await ingestor(folder).pendantID(connected: "NEW")
        XCTAssertEqual(id, "OLD")
    }

    func testNoPageIsStoredWhileTheIDIsNotSettled() async throws {
        let folder = try makeFolder()
        let old = try PendantPageIngestor(rootURL: vault(folder))
        _ = try await old.ingest(PendantStorageBufferTests.makePendantAllMessage(sequence: 1, pageIndex: 1), deviceID: "A")
        _ = try await old.ingest(PendantStorageBufferTests.makePendantAllMessage(sequence: 2, pageIndex: 2), deviceID: "B")
        let ingestor = try ingestor(folder)
        let message = PendantStorageBufferTests.makePendantAllMessage()
        do {
            _ = try await ingestor.ingest(message, deviceID: "A")
            XCTFail("Expected an error")
        } catch {
            XCTAssertEqual(error as? PendantIDError, .severalPendants(2))
        }
        let count = await ingestor.recordCount()
        XCTAssertEqual(count, 2)

        // A failure is not remembered: the same ingestor goes on when the file says which ID to use.
        try Data(#"{"version":1,"pendantID":"B"}"#.utf8).write(to: folder.appendingPathComponent(PendantIDStore.fileName))
        let stored = try await ingestor.ingest(message, deviceID: "A")
        guard case .stored(let record)? = stored?.result else { return XCTFail("Expected storage") }
        XCTAssertEqual(record.identity.deviceID, "B")
    }

    func testWithoutAStoreTheConnectedIDIsUsed() async throws {
        let ingestor = try PendantPageIngestor(rootURL: vault(try makeFolder()))
        for connected in ["A", "B"] {
            let id = try await ingestor.pendantID(connected: connected)
            XCTAssertEqual(id, connected)
        }
    }

    private func makeFolder() throws -> URL {
        let folder = try PageFixtures.makeRoot("PendantIDStoreTests")
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    private func deletedList(_ folder: URL) -> URL { folder.appendingPathComponent("deleted-pendant-encounters.json") }

    private func delete(_ devices: [String], in folder: URL) throws {
        var list = DeletedEncounterRegistry(fileURL: deletedList(folder))
        try list.insert(devices.map {
            DeletedPage(identity: PendantPageIdentity(deviceID: $0, sessionID: "1", runID: "1", sequence: 0, pageIndex: 0), time: nil)
        })
    }

    private func vault(_ folder: URL) -> URL { folder.appendingPathComponent("RawPageVault", isDirectory: true) }

    private func ingestor(_ folder: URL) throws -> PendantPageIngestor {
        try PendantPageIngestor(rootURL: vault(folder), idStore: PendantIDStore(folder: folder))
    }
}
