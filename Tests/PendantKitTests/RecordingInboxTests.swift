import Domain
import Foundation
import XCTest
@testable import PendantKit

/// Made-up recordings of any device, as the iPhone sends them.
enum MadeUpInbox {
    static func item(_ part: SoundPart) throws -> BundledPage { item(InboxName.part(recording: part.header.recording, number: part.header.number), try part.encoded()) }
    static func item(_ name: InboxName, _ data: Data) -> BundledPage { BundledPage(name: name.text, sha256: PendantPageLedger.sha256Hex(data), data: data) }

    /// Parts of 0.1 seconds, and the end part.
    static func parts(_ count: Int, of id: UUID, device: String? = "Plaud", original: SoundPart.Original? = nil, hertz: Float = 440) throws -> [SoundPart] {
        try (0...count).map { number in
            var part = try MadeUpSound.part(number, of: id, at: Double(number) * 0.1, end: number == count ? .complete : nil)
            part.header.device = device.map { .init(name: $0) }
            part.header.original = original
            if hertz != 440, number < count {
                let encoder = try OpusVoiceEncoder(), sound = MadeUpSound.sine(1_600, hertz: hertz)
                part.packets = try stride(from: 0, to: 1_600, by: 320).map { try encoder.encode(Array(sound[$0..<$0 + 320])) }
            }
            return part
        }
    }

    static func pieces(_ data: Data, of id: UUID, bytes: Int) -> (hash: String, items: [BundledPage]) {
        let hash = PendantPageLedger.sha256Hex(data), count = (data.count + bytes - 1) / bytes
        return (hash, (0..<count).map { item(.piece(recording: id, original: hash, index: $0, count: count), Data(data[($0 * bytes)..<min(data.count, ($0 + 1) * bytes)])) })
    }
}

final class RecordingInboxTests: XCTestCase {
    private let id = UUID()
    private var library = URL(fileURLWithPath: "/")
    private struct Full: Error {}

    override func setUpWithError() throws { library = try PageFixtures.makeRoot("Inbox") }
    override func tearDown() { try? FileManager.default.removeItem(at: library) }

    private func files(_ kind: String) -> [String] {
        let home = library.appendingPathComponent("Inbox/\(kind)/\(id.uuidString)")
        return ((try? FileManager.default.subpathsOfDirectory(atPath: home.path)) ?? []).sorted()
    }

    func testAPartIsConfirmedWithTheBytesThatCame() async throws {
        let inbox = RecordingInbox(libraryFolder: library), items = try MadeUpInbox.parts(2, of: id).map(MadeUpInbox.item)
        let result = try await inbox.store(PageBundle.encode(items))
        XCTAssertEqual(result.answer.pages, items.map { PageAnswer(name: $0.name, sha256: $0.sha256) })
        XCTAssertEqual(result.changed, [id])
        XCTAssertEqual(try Data(contentsOf: library.appendingPathComponent("Inbox/parts/\(id.uuidString)/00000001.part")), items[1].data)
        let again = await inbox.store(items)
        XCTAssertEqual(again.answer, result.answer)
        XCTAssertEqual(again.changed, [])
    }

    func testNoHashWithoutAFlushAndNoneWithoutTheReadBack() async throws {
        let items = try MadeUpInbox.parts(2, of: id).map(MadeUpInbox.item), library = library, id = id
        for bad in [DiskFlush(handOver: { _ in }, writeOut: { _ in throw Full() }), DiskFlush(handOver: { _ in throw Full() }, writeOut: { _ in })] {
            let result = await RecordingInbox(libraryFolder: library, disk: bad).store(items)
            XCTAssertEqual(Set(result.answer.pages.map(\.problem)), [PageAnswer.Problem.notStored])
            XCTAssertTrue(result.answer.pages.allSatisfy { $0.sha256 == nil })
        }
        // The disk says that all is well, and then gives other bytes.
        let lying = DiskFlush(handOver: { _ in }, writeOut: { _ in
            try? Data("x".utf8).write(to: library.appendingPathComponent("Inbox/parts/\(id.uuidString)/00000000.part"))
        })
        let result = await RecordingInbox(libraryFolder: library, disk: lying).store(items)
        XCTAssertEqual(result.answer.pages.map(\.problem), [PageAnswer.Problem.notStored, nil, nil])
        // And then the disk is good again.
        let good = await RecordingInbox(libraryFolder: library).store(items)
        XCTAssertEqual(good.answer.pages.map(\.sha256), items.map(\.sha256))
    }

    func testASecondDifferentPartDoesNotReplaceTheFirst() async throws {
        let inbox = RecordingInbox(libraryFolder: library)
        let first = try MadeUpInbox.item(MadeUpInbox.parts(1, of: id)[0]), second = try MadeUpInbox.item(MadeUpInbox.parts(1, of: id, hertz: 900)[0])
        _ = await inbox.store([first])
        let result = await inbox.store([second])
        XCTAssertEqual(result.answer.pages[0].problem, PageAnswer.Problem.conflict)
        XCTAssertNil(result.answer.pages[0].sha256)
        XCTAssertEqual(try Data(contentsOf: library.appendingPathComponent("Inbox/parts/\(id.uuidString)/00000000.part")), first.data)
        XCTAssertEqual(files("other-parts").count, 1)
        _ = await inbox.store([second])
        XCTAssertEqual(files("other-parts").count, 1, "the same second copy again is one file")
    }

    func testTheSameOriginalFromTheOtherAppIsNoConflict() async throws {
        let inbox = RecordingInbox(libraryFolder: library), original = SoundPart.Original(name: "a.m4a", sha256: String(repeating: "b", count: 64))
        _ = await inbox.store([try MadeUpInbox.item(MadeUpInbox.parts(1, of: id, original: original)[0])])
        let result = await inbox.store([try MadeUpInbox.item(MadeUpInbox.parts(1, of: id, original: original, hertz: 900)[0])])
        XCTAssertEqual(result.answer.pages[0].problem, PageAnswer.Problem.alreadyHere)
        XCTAssertEqual(files("other-parts"), [])
    }

    func testADamagedPartIsKeptApartAndAGoodOneRepairsTheMac() async throws {
        let inbox = RecordingInbox(libraryFolder: library), good = try MadeUpInbox.item(MadeUpInbox.parts(1, of: id)[0])
        var bytes = good.data
        bytes[bytes.count / 2] ^= 1
        let bad = await inbox.store([MadeUpInbox.item(.part(recording: id, number: 0), bytes)])
        XCTAssertEqual(bad.answer.pages[0].problem, PageAnswer.Problem.damaged)
        XCTAssertEqual(files("parts"), [])
        XCTAssertEqual(files("other-parts").count, 1)
        _ = await inbox.store([good])
        let file = library.appendingPathComponent("Inbox/parts/\(id.uuidString)/00000000.part")
        try Data("went bad".utf8).write(to: file)
        let repaired = await inbox.store([good])
        XCTAssertEqual(repaired.answer.pages[0].sha256, good.sha256)
        XCTAssertEqual(try Data(contentsOf: file), good.data)
        XCTAssertEqual(files("other-parts").count, 2)
    }

    func testBadNamesAndHashes() async throws {
        let inbox = RecordingInbox(libraryFolder: library), part = try MadeUpInbox.parts(1, of: id)[0], data = try part.encoded(), hash = PendantPageLedger.sha256Hex(data)
        let names = ["", "\(id)", "\(id)/01", "\(id)/-1", "\(id)/+1", "\(id.uuidString.lowercased())/0", "\(id)/../0", "\(id)/1000001", "x/0",
                     "\(id)/original/\(hash)/0", "\(id)/original/\(hash)/1-1", "\(id)/original/\(hash.uppercased())/0-1", "\(id)/original/../../x/0-1", "\(id)/0/", "\(id)/1", "\(UUID())/0"]
        let result = await inbox.store(names.map { BundledPage(name: $0, sha256: hash, data: data) })
        XCTAssertEqual(result.answer.pages.map(\.problem), names.map { _ in PageAnswer.Problem.badName })
        let wrong = await inbox.store([BundledPage(name: "\(id)/0", sha256: String(repeating: "0", count: 64), data: data)])
        XCTAssertEqual(wrong.answer.pages[0].problem, PageAnswer.Problem.badHash)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: library.path), [])
    }

    func testAnOriginalInPiecesIsCheckedAsAWhole() async throws {
        let inbox = RecordingInbox(libraryFolder: library), data = Data((0..<2_500).map { UInt8($0 % 251) }), (hash, items) = MadeUpInbox.pieces(data, of: id, bytes: 1_000)
        let first = await inbox.store([items[2], items[0]])
        XCTAssertEqual(first.answer.pages.map(\.sha256), [items[2].sha256, items[0].sha256])
        var state = try await inbox.states(rows: [])
        XCTAssertEqual(state, [RecordingState(id: id, place: "arriving", originals: [.init(sha256: hash, missing: [1], isWhole: false)])])
        _ = await inbox.store([items[1]])
        state = try await RecordingInbox(libraryFolder: library).states(rows: [])
        XCTAssertEqual(state[0].originals, [.init(sha256: hash, missing: [], isWhole: true)])
        let copy = library.appendingPathComponent("copy")
        try await inbox.copyOriginal(hash, of: id, to: copy)
        XCTAssertEqual(try Data(contentsOf: copy), data)
    }

    func testPiecesThatDoNotGiveTheOriginalAreNotWhole() async throws {
        let inbox = RecordingInbox(libraryFolder: library), hash = String(repeating: "c", count: 64)
        _ = await inbox.store([MadeUpInbox.item(.piece(recording: id, original: hash, index: 0, count: 1), Data([1]))])
        let state = try await inbox.states(rows: [])
        XCTAssertEqual(state[0].originals, [.init(sha256: hash, missing: [], isWhole: false)])
        XCTAssertFalse(state[0].isComplete)
    }

    func testTheStateNamesMissingParts() async throws {
        let inbox = RecordingInbox(libraryFolder: library), items = try MadeUpInbox.parts(4, of: id).map(MadeUpInbox.item)
        _ = await inbox.store([items[1], items[3]])
        var state = try await inbox.states(rows: [])[0]
        XCTAssertEqual(state.missing, [0, 2])
        XCTAssertFalse(state.hasEnd)
        _ = await inbox.store(items)
        state = try await inbox.states(rows: [])[0]
        XCTAssertEqual(state, RecordingState(id: id, place: "arriving", hasEnd: true))
        XCTAssertTrue(state.isComplete)
    }

    func testAfterAMarkNothingIsStored() async throws {
        let inbox = RecordingInbox(libraryFolder: library), items = try MadeUpInbox.parts(1, of: id).map(MadeUpInbox.item)
        try await inbox.mark(id, as: .deleted) // before anything arrived
        var result = await RecordingInbox(libraryFolder: library).store(items)
        XCTAssertEqual(result.answer.pages.map(\.problem), ["deleted", "deleted"])
        XCTAssertEqual(files("parts"), [])
        var state = try await inbox.states(rows: [])
        XCTAssertEqual(state, [RecordingState(id: id, place: "deleted")])
        try await inbox.mark(id, as: .textOnly) // a deletion stays a deletion
        state = try await inbox.states(rows: [])
        XCTAssertEqual(state[0].place, "deleted")

        let other = UUID()
        try await inbox.mark(other, as: .textOnly)
        result = await inbox.store(try MadeUpInbox.parts(1, of: other).map(MadeUpInbox.item))
        XCTAssertEqual(result.answer.pages.map(\.problem), ["textOnly", "textOnly"])
    }

    func testFilesGoOnlyWithAMark() async throws {
        let inbox = RecordingInbox(libraryFolder: library)
        _ = await inbox.store(try MadeUpInbox.parts(1, of: id).map(MadeUpInbox.item))
        do { try await inbox.removeFiles(of: id); XCTFail("no mark") } catch {}
        XCTAssertEqual(files("parts").count, 2)
        try await inbox.mark(id, as: .deleted)
        try await inbox.removeFiles(of: id)
        XCTAssertEqual(files("parts"), [])
    }

    func testAMarkThatCannotBeSavedIsAnErrorAndDoesNotCount() async throws {
        let inbox = RecordingInbox(libraryFolder: library, disk: DiskFlush(handOver: { _ in }, writeOut: { _ in throw Full() }))
        do { try await inbox.mark(id, as: .deleted); XCTFail("the disk is full") } catch {}
        // The person was told that it failed. It must not happen later.
        var state = try await RecordingInbox(libraryFolder: library).states(rows: [])
        XCTAssertFalse(state.contains { $0.place == "deleted" })
        try await RecordingInbox(libraryFolder: library).mark(id, as: .textOnly)
        do { try await RecordingInbox(libraryFolder: library, disk: DiskFlush(handOver: { _ in }, writeOut: { _ in throw Full() })).mark(id, as: .deleted); XCTFail("the disk is full") } catch {}
        state = try await RecordingInbox(libraryFolder: library).states(rows: [])
        XCTAssertEqual(state.map(\.place), ["textOnly"])
    }

    /// The pieces were confirmed, and then the app stopped before the note.
    func testAWholeOriginalIsFoundLater() async throws {
        let data = Data(repeating: 9, count: 10), (hash, items) = MadeUpInbox.pieces(data, of: id, bytes: 5)
        _ = await RecordingInbox(libraryFolder: library).store(items)
        let note = library.appendingPathComponent("Inbox/notes/\(id.uuidString).json")
        try Data(#"{"version":1}"#.utf8).write(to: note)
        let state = try await RecordingInbox(libraryFolder: library).states(rows: [])
        XCTAssertEqual(state[0].originals, [.init(sha256: hash, missing: [], isWhole: true)])
    }

    func testAnOriginalThatLostAPieceIsNotComplete() async throws {
        let (hash, items) = MadeUpInbox.pieces(Data(repeating: 9, count: 10), of: id, bytes: 5), inbox = RecordingInbox(libraryFolder: library)
        _ = await inbox.store(items + (try MadeUpInbox.parts(1, of: id).map(MadeUpInbox.item)))
        var state = try await inbox.states(rows: [])[0]
        XCTAssertTrue(state.isComplete)
        let home = library.appendingPathComponent("Inbox/originals/\(id.uuidString)/\(hash)")
        try FileManager.default.moveItem(at: home.appendingPathComponent("00000001-00000002"), to: library.appendingPathComponent("lost"))
        state = try await inbox.states(rows: [])[0]
        XCTAssertFalse(state.isComplete)
    }

    /// Another version of the app can cut the same file in another way.
    func testTheSameOriginalWithOtherSoundIsAConflict() async throws {
        let inbox = RecordingInbox(libraryFolder: library), original = SoundPart.Original(name: "a.m4a", sha256: String(repeating: "b", count: 64))
        _ = await inbox.store([try MadeUpInbox.item(MadeUpInbox.parts(1, of: id, original: original)[1])]) // the end
        let result = await inbox.store([try MadeUpInbox.item(MadeUpInbox.parts(2, of: id, original: original)[1])]) // sound
        XCTAssertEqual(result.answer.pages[0].problem, PageAnswer.Problem.conflict)
    }

    func testANoteThatCannotBeReadBlocksOnlyItsRecording() async throws {
        let notes = library.appendingPathComponent("Inbox/notes"), other = UUID()
        try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
        try Data("{".utf8).write(to: notes.appendingPathComponent("\(id.uuidString).json"))
        let inbox = RecordingInbox(libraryFolder: library)
        let result = await inbox.store(try (MadeUpInbox.parts(0, of: id) + MadeUpInbox.parts(0, of: other)).map(MadeUpInbox.item))
        XCTAssertEqual(result.answer.pages.map(\.problem), ["notStored", nil])
        let states = try await inbox.states(rows: [])
        XCTAssertEqual(states.first { $0.id == id }?.place, "problem")
        XCTAssertEqual(states.first { $0.id == other }?.place, "arriving")
        do { try await inbox.mark(id, as: .deleted); XCTFail("the note would be lost") } catch {}
    }

    func testAnInboxThatCannotBeReadIsAnErrorAndNotEmpty() async throws {
        try Data().write(to: library.appendingPathComponent("Inbox")) // a file in the place of the folder
        do { _ = try await RecordingInbox(libraryFolder: library).states(rows: []); XCTFail("not empty") } catch {}
    }
}
