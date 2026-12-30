import Foundation
import XCTest
@testable import PendantKit

final class DeletedEncounterRegistryTests: XCTestCase {
    private var folder: URL!
    private var file: URL { folder.appendingPathComponent("deleted-pendant-encounters.json") }

    override func setUpWithError() throws { folder = try PageFixtures.makeRoot("registry") }
    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private func page(_ n: Int, time: UInt64? = 5) -> DeletedPage {
        DeletedPage(identity: PendantPageIdentity(deviceID: "d", sessionID: "s\(n / 3)", runID: "r", sequence: n, pageIndex: n), time: time)
    }

    func testRemembersPagesAndTimesAcrossReloads() throws {
        var registry = DeletedEncounterRegistry(fileURL: file)
        XCTAssertTrue(registry.isEmpty)
        XCTAssertEqual(try registry.insert([page(0), page(1, time: nil)]), [page(0), page(1, time: nil)])
        XCTAssertEqual(try registry.insert([page(1), page(4)]), [page(4)], "only what is new is returned")
        let again = DeletedEncounterRegistry(fileURL: file)
        XCTAssertEqual(Set(again.pages), [page(0), page(1, time: nil), page(4)])
        XCTAssertTrue(again.contains(page(1).identity, rawPageHash: "h"))
        XCTAssertFalse(again.contains(page(2).identity, rawPageHash: "h"))
        XCTAssertEqual(again.keys, Set([0, 1, 4].map { page($0).identity.stableKey }))
        registry = again
        try registry.remove([page(4)])
        XCTAssertFalse(DeletedEncounterRegistry(fileURL: file).contains(page(4).identity, rawPageHash: "h"))
    }

    func testAnotherPageWithTheSameNumberIsNotDeleted() throws {
        let old = DeletedPage(identity: page(0).identity, time: 5, rawPageHash: "old"), new = DeletedPage(identity: page(0).identity, time: 9, rawPageHash: "new")
        var registry = DeletedEncounterRegistry(fileURL: file)
        try registry.insert([old, page(1)])
        registry = DeletedEncounterRegistry(fileURL: file)
        XCTAssertNil(registry.damagedFile)
        XCTAssertEqual(Set(registry.pages), [old, page(1)], "the hash is kept")
        XCTAssertTrue(registry.contains(old.identity, rawPageHash: "old"))
        XCTAssertFalse(registry.contains(old.identity, rawPageHash: "new"))
        XCTAssertTrue(registry.contains(page(1).identity, rawPageHash: "any"), "an entry without a hash")
        // The user deletes the new audio too: both stay deleted.
        XCTAssertEqual(try registry.insert([new]), [new])
        XCTAssertEqual(try registry.insert([old, new]), [])
        registry = DeletedEncounterRegistry(fileURL: file)
        XCTAssertTrue(registry.contains(old.identity, rawPageHash: "old"))
        XCTAssertTrue(registry.contains(old.identity, rawPageHash: "new"))
        try registry.remove([new])
        XCTAssertEqual(Set(DeletedEncounterRegistry(fileURL: file).pages), [old, page(1)])
    }

    func testAFileWithoutHashesLoads() throws {
        try Data(#"{"version":2,"keys":[],"bursts":[{"device":"d","session":"s0","run":"r","pages":[[0,0,5],[1,1,-1]]}]}"#.utf8).write(to: file)
        let registry = DeletedEncounterRegistry(fileURL: file)
        XCTAssertNil(registry.damagedFile)
        XCTAssertEqual(Set(registry.pages), [page(0), page(1, time: nil)])
        XCTAssertTrue(registry.contains(page(0).identity, rawPageHash: "any"))
    }

    func testTheOldListLoadsAndEachKeyIsOnePage() throws {
        try JSONEncoder().encode([page(0).identity.stableKey]).write(to: file)
        var registry = DeletedEncounterRegistry(fileURL: file)
        XCTAssertNil(registry.damagedFile)
        XCTAssertTrue(registry.contains(page(0).identity, rawPageHash: "h"))
        XCTAssertFalse(registry.contains(page(1).identity, rawPageHash: "h"))
        try registry.insert([page(7)])
        XCTAssertEqual(DeletedEncounterRegistry(fileURL: file).keys, [page(0).identity.stableKey, page(7).identity.stableKey])
    }

    func testADamagedFileBlocksWritesAcrossLaunches() throws {
        try Data("not json".utf8).write(to: file)
        var registry = DeletedEncounterRegistry(fileURL: file)
        XCTAssertTrue(registry.isEmpty)
        let copy = try XCTUnwrap(registry.damagedFile)
        XCTAssertEqual(copy, file)
        XCTAssertThrowsError(try registry.insert([page(0)]))
        XCTAssertEqual(try Data(contentsOf: copy), Data("not json".utf8))
        XCTAssertEqual(DeletedEncounterRegistry(fileURL: file).damagedFile, file)
    }

    func testADamagedFileThatCannotBeMovedIsNeverOverwritten() throws {
        try Data("not json".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
        var registry = DeletedEncounterRegistry(fileURL: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        XCTAssertEqual(registry.damagedFile, file)
        XCTAssertThrowsError(try registry.insert([page(0)]))
        XCTAssertFalse(registry.contains(page(0).identity, rawPageHash: "h"))
        XCTAssertEqual(try Data(contentsOf: file), Data("not json".utf8))
    }

    func testReadPermissionFailureNeverOverwritesOrMovesHistory() throws {
        var registry = DeletedEncounterRegistry(fileURL: file)
        try registry.insert([page(0)])
        let expected = try Data(contentsOf: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path) }
        var denied = DeletedEncounterRegistry(fileURL: file)
        XCTAssertEqual(denied.historyProblem, .unreadable)
        XCTAssertThrowsError(try denied.insert([page(1)]))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        XCTAssertEqual(try Data(contentsOf: file), expected)
        XCTAssertNil(DeletedEncounterRegistry(fileURL: file).historyProblem)
    }

    func testUnknownVersionAndMissingPrimaryCannotResetHistory() throws {
        try Data(#"{"version":3,"keys":[],"bursts":[]}"#.utf8).write(to: file)
        XCTAssertEqual(DeletedEncounterRegistry(fileURL: file).historyProblem, .unsupportedVersion)
        try FileManager.default.removeItem(at: file)
        var registry = DeletedEncounterRegistry(fileURL: file)
        try registry.insert([page(1)])
        try FileManager.default.removeItem(at: file)
        XCTAssertNotNil(DeletedEncounterRegistry(fileURL: file).damagedFile)
        XCTAssertThrowsError(try registry.insert([page(2)]))
        try FileManager.default.copyItem(at: file.appendingPathExtension("backup"), to: file)
        XCTAssertTrue(DeletedEncounterRegistry(fileURL: file).contains(page(1).identity, rawPageHash: "h"))
    }

    func testDamagedBoundariesAreKeptToo() throws {
        let file = folder.appendingPathComponent("conversation-boundaries.json")
        try Data("{".utf8).write(to: file)
        var boundaries = ConversationBoundaries(fileURL: file)
        let copy = try XCTUnwrap(boundaries.damagedFile)
        XCTAssertThrowsError(try boundaries.split(at: ["a"]))
        XCTAssertEqual(try Data(contentsOf: copy), Data("{".utf8))
        XCTAssertEqual(ConversationBoundaries(fileURL: file).damagedFile, file)
    }
}
