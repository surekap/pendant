import XCTest
@testable import Pendant

/// A deleted recording must not come back from the Mac, also when the Mac is away for days.
final class SoundDeletionsTests: XCTestCase {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("deletions-\(UUID().uuidString)", isDirectory: true)
    private var file: URL { folder.appendingPathComponent("deleted-sounds.json") }
    override func setUpWithError() throws { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    func testADeletionStaysUntilTheMacConfirmsIt() throws {
        let one = UUID(), two = UUID()
        var deletions = try SoundDeletions(file: file)
        XCTAssertEqual(deletions.ids, [])
        try deletions.add(one)
        XCTAssertEqual(try SoundDeletions(file: file).ids, [one], "it is on the disk at once")
        try deletions.add(two)
        try deletions.add(one)
        try deletions.confirmed([one, UUID()])
        XCTAssertEqual(deletions.ids, [two])
        XCTAssertEqual(try SoundDeletions(file: file).ids, [two])
    }

    func testAFileThatCannotBeReadIsNeverAnEmptyList() throws {
        try Data("no list".utf8).write(to: file)
        XCTAssertThrowsError(try SoundDeletions(file: file))
        XCTAssertEqual(try Data(contentsOf: file), Data("no list".utf8))
    }

    /// Then the caller must not delete the sound.
    func testWhatCouldNotBeWrittenIsAnError() throws {
        var deletions = try SoundDeletions(file: folder.appendingPathComponent("missing/deleted.json"))
        XCTAssertThrowsError(try deletions.add(UUID()))
        XCTAssertEqual(deletions.ids, [])
    }
}
