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
        XCTAssertTrue(again.contains(page(1).identity))
        XCTAssertFalse(again.contains(page(2).identity))
        XCTAssertEqual(again.keys, Set([0, 1, 4].map { page($0).identity.stableKey }))
        registry = again
        try registry.remove([page(4)])
        XCTAssertFalse(DeletedEncounterRegistry(fileURL: file).contains(page(4).identity))
    }

    func testTheOldListLoadsAndEachKeyIsOnePage() throws {
        try JSONEncoder().encode([page(0).identity.stableKey]).write(to: file)
        var registry = DeletedEncounterRegistry(fileURL: file)
        XCTAssertNil(registry.damagedFile)
        XCTAssertTrue(registry.contains(page(0).identity))
        XCTAssertFalse(registry.contains(page(1).identity))
        try registry.insert([page(7)])
        XCTAssertEqual(DeletedEncounterRegistry(fileURL: file).keys, [page(0).identity.stableKey, page(7).identity.stableKey])
    }

    func testADamagedFileIsKeptUnderAnotherNameAndReportedOnce() throws {
        try Data("not json".utf8).write(to: file)
        var registry = DeletedEncounterRegistry(fileURL: file)
        XCTAssertTrue(registry.isEmpty)
        let copy = try XCTUnwrap(registry.damagedFile)
        XCTAssertNotEqual(copy, file)
        try registry.insert([page(0)])
        XCTAssertEqual(try Data(contentsOf: copy), Data("not json".utf8))
        XCTAssertNil(DeletedEncounterRegistry(fileURL: file).damagedFile)
    }

    func testADamagedFileThatCannotBeMovedIsNeverOverwritten() throws {
        try Data("not json".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
        var registry = DeletedEncounterRegistry(fileURL: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        XCTAssertEqual(registry.damagedFile, file)
        XCTAssertThrowsError(try registry.insert([page(0)]))
        XCTAssertFalse(registry.contains(page(0).identity))
        XCTAssertEqual(try Data(contentsOf: file), Data("not json".utf8))
    }

    func testDamagedBoundariesAreKeptToo() throws {
        let file = folder.appendingPathComponent("conversation-boundaries.json")
        try Data("{".utf8).write(to: file)
        var boundaries = ConversationBoundaries(fileURL: file)
        let copy = try XCTUnwrap(boundaries.damagedFile)
        try boundaries.split(at: ["a"])
        XCTAssertEqual(try Data(contentsOf: copy), Data("{".utf8))
        XCTAssertEqual(ConversationBoundaries(fileURL: file).splitBefore, ["a"])
    }
}
