import XCTest
@testable import PendantKit

final class OwnerProfileTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("owner-profile-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private var file: URL { root.appendingPathComponent("owner.json") }

    func testASavedProfileLoadsAgain() throws {
        try OwnerProfile(name: "Robin").save(root: root)
        XCTAssertEqual(OwnerProfile.load(root: root).name, "Robin")
        XCTAssertEqual(file.lastPathComponent, OwnerProfile.fileName)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    func testAMissingFileGivesNoName() {
        XCTAssertNil(OwnerProfile.load(root: root).name)
    }

    func testUnreadableAndInvalidFilesGiveNoNameAndCanBeSavedOver() throws {
        try Data("not json {".utf8).write(to: file)
        XCTAssertNil(OwnerProfile.load(root: root).name)
        try Data("[1,2]".utf8).write(to: file)
        XCTAssertNil(OwnerProfile.load(root: root).name)
        try Data("{\"name\": 5}".utf8).write(to: file)
        XCTAssertNil(OwnerProfile.load(root: root).name)
        try OwnerProfile(name: "Robin").save(root: root)
        XCTAssertEqual(OwnerProfile.load(root: root).name, "Robin")
    }

    func testAFileThatIsADirectoryGivesNoName() throws {
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        XCTAssertNil(OwnerProfile.load(root: root).name)
    }

    func testSavingToAMissingFolderThrows() {
        let missing = root.appendingPathComponent("nope")
        XCTAssertThrowsError(try OwnerProfile(name: "A").save(root: missing))
    }

    func testTheNameIsTrimmedAndAnEmptyNameIsNil() throws {
        XCTAssertEqual(OwnerProfile(name: "  Robin \n").name, "Robin")
        XCTAssertNil(OwnerProfile(name: "   ").name)
        XCTAssertNil(OwnerProfile(name: "").name)
        try Data("{\"name\": \"  Robin  \"}".utf8).write(to: file)
        XCTAssertEqual(OwnerProfile.load(root: root).name, "Robin")
        try Data("{\"name\": \"   \"}".utf8).write(to: file)
        XCTAssertNil(OwnerProfile.load(root: root).name)
    }

    func testIsOwnerComparesTrimmedNamesExactly() {
        let owner = OwnerProfile(name: "Sam")
        XCTAssertTrue(owner.isOwner("Sam"))
        XCTAssertTrue(owner.isOwner(" Sam \n"))
        XCTAssertFalse(owner.isOwner("sam"))
        XCTAssertFalse(owner.isOwner("SAM"))
        XCTAssertFalse(owner.isOwner("Casey"))
        XCTAssertFalse(owner.isOwner(""))
        XCTAssertFalse(OwnerProfile().isOwner(""))
        XCTAssertFalse(OwnerProfile().isOwner("Sam"))
    }

    func testTheSameLettersInTwoUnicodeFormsAreOneName() {
        XCTAssertTrue(OwnerProfile(name: "Jos\u{E9}").isOwner("Jose\u{301}"))
    }

    func testRenamingTheOwnerMovesTheMark() {
        var owner = OwnerProfile(name: "Robin")
        owner.personRenamed(from: "Robin", to: "R Smith")
        XCTAssertTrue(owner.isOwner("R Smith"))
        XCTAssertFalse(owner.isOwner("Robin"))
    }

    func testARenameOfOnlyUpperAndLowerCaseOfTheOwnerFollows() {
        var owner = OwnerProfile(name: "sam")
        owner.personRenamed(from: "sam", to: "Sam")
        XCTAssertEqual(owner.name, "Sam")
    }

    func testACaseTwinRenamedDoesNotMoveTheMark() {
        var owner = OwnerProfile(name: "Sam")
        owner.personRenamed(from: "sam", to: "Pat")
        XCTAssertEqual(owner.name, "Sam")
        var other = OwnerProfile(name: "sam")
        other.personRenamed(from: "Sam", to: "Pat")
        XCTAssertEqual(other.name, "sam")
    }

    func testARenameOfAnotherPersonChangesNothing() {
        var owner = OwnerProfile(name: "Robin")
        owner.personRenamed(from: "Casey", to: "Alex")
        XCTAssertEqual(owner.name, "Robin")
    }

    func testRenamingTheOwnerToAnEmptyNameClearsTheMark() {
        var owner = OwnerProfile(name: "Robin")
        owner.personRenamed(from: "Robin", to: "  ")
        XCTAssertNil(owner.name)
    }

    func testRenamingAnotherPersonToTheOwnersNameKeepsTheMark() {
        var owner = OwnerProfile(name: "Robin")
        owner.personRenamed(from: "Casey", to: "Robin")
        XCTAssertEqual(owner.name, "Robin")
    }

    func testMarkingMovesTheMarkAndClearingRemovesIt() {
        var owner = OwnerProfile(name: "Robin")
        owner.mark(" Casey ")
        XCTAssertEqual(owner.name, "Casey")
        XCTAssertFalse(owner.isOwner("Robin"))
        owner.mark("   ")
        XCTAssertNil(owner.name)
        owner.mark("Alex")
        owner.clear()
        XCTAssertNil(owner.name)
    }

    func testOnlyOneOfTwoCaseTwinsIsTheOwner() {
        let owner = OwnerProfile(name: "Sam")
        XCTAssertEqual(["Sam", "sam"].filter(owner.isOwner), ["Sam"])
    }

    func testTheFileHoldsOnlyTheName() throws {
        try OwnerProfile(name: "Robin").save(root: root)
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
        XCTAssertEqual(object?["name"] as? String, "Robin")
        XCTAssertEqual(object?.count, 1)
    }
}
