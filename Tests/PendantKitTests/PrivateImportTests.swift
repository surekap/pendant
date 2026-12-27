import Domain
import Foundation
import XCTest
@testable import PendantKit

/// The mark goes with the audio, whatever makes new recordings out of the same pages.
final class PrivateImportTests: XCTestCase {
    private static let base: UInt64 = 1_760_000_000_000
    private var root: URL!
    private var store: LocalLibraryStore!
    private var ledger: PendantPageLedger!
    private var packets: [Data] = []
    private var gap: UInt64 = 120_000
    private var createFails = false
    private var merges: MergedRecordings { MergedRecordings(root: root) }
    private var boundaries: ConversationBoundaries { ConversationBoundaries(fileURL: root.appendingPathComponent("conversation-boundaries.json")) }

    override func setUp() async throws {
        root = try PageFixtures.makeRoot("PrivateImport")
        store = try LocalLibraryStore(rootURL: root)
        ledger = try PendantPageLedger.shared(rootURL: root.appendingPathComponent("RawPageVault", isDirectory: true))
        packets = try PageFixtures.encodedPackets(frameSizes: (0..<60).map { $0.isMultiple(of: 2) ? 320 : 640 })
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private func id(_ n: Int) -> PendantPageIdentity { PendantPageIdentity(deviceID: "d", sessionID: "1", runID: "1", sequence: n, pageIndex: n) }

    /// Page `n` was recorded at `n` seconds.
    private func arrive(_ pages: some Sequence<Int>) throws {
        for n in pages {
            _ = try ledger.ingest(PageFixtures.flashPage(timestamp: Self.base + UInt64(n) * 1_000, opus: packets[n % 60]), for: id(n))
        }
    }

    private func date(_ milliseconds: UInt64?) -> Date? { milliseconds.map { Date(timeIntervalSince1970: Double($0) / 1_000) } }

    /// The import of the app, without the parts that need the app.
    @discardableResult
    private func importPages(beforeSaving: () async throws -> Void = {}) async throws -> [LibraryRecording] {
        let known = await store.recordings()
        let pipeline = try PendantLibraryPages(vaultRootURL: root.appendingPathComponent("RawPageVault", isDirectory: true), encounterGapMilliseconds: gap, boundaries: boundaries,
                                               deleted: DeletedEncounterRegistry(fileURL: root.appendingPathComponent("deleted-pendant-encounters.json")), library: known).pipeline()
        var marks = pipeline.privateImport(of: pipeline.describeForLibrary().exportedSessions, into: known) { self.date($0.earliestTimestampMilliseconds) }
        try await beforeSaving()
        for session in marks.sessions {
            let path = session.mediaRelativePath, sources = marks.sources(of: session)
            let anchors = session.pageOffsets.map { ClockAnchor(audioOffset: $0.startSeconds, wallTime: date($0.timestampMilliseconds)!) }
            switch session.target(in: await store.recordings(), startedAt: date(session.earliestTimestampMilliseconds)) {
            case .existing(let first, let leftovers):
                if first.mediaRelativePath != path {
                    guard marks.mayChange(first.id) else { continue }
                    try await store.update(id: first.id, privateWith: sources) {
                        ($0.pendantEncounterKey, $0.mediaRelativePath, $0.clockAnchors, $0.endedAt) = (session.encounterKey, path, anchors, date(session.latestTimestampMilliseconds))
                    }
                }
                try merges.addAll(MergedRecordings.unnoted(leftovers, into: first.id, entries: try merges.entries), into: first.id)
            case .nothingToDo: break
            case .new:
                if createFails { marks.failed(session, in: await store.recordings()); continue }
                try await store.create(LibraryRecording(title: "Pendant recording", source: .pendant(deviceName: "P"), mediaRelativePath: path,
                                                        startedAt: date(session.earliestTimestampMilliseconds)!, endedAt: date(session.latestTimestampMilliseconds),
                                                        clockAnchors: anchors, pendantEncounterKey: session.encounterKey), privateWith: sources)
            }
        }
        return await store.recordings().sorted { $0.startedAt < $1.startedAt }
    }

    private func mark(_ recording: LibraryRecording, _ on: Bool = true) async throws { try await store.update(id: recording.id) { $0.setPrivate(on) } }
    private func cut(at page: Int) throws {
        var stored = boundaries
        try stored.split(at: [PendantVaultSessionPipeline.pageKey(for: id(page))])
    }

    func testBothPartsOfACutArePrivateAndTheNeighboursAreNot() async throws {
        try arrive(1...10)
        try arrive(200...205)
        try arrive(400...405)
        let three = try await importPages()
        XCTAssertEqual(three.map(\.isPrivate), [false, false, false])
        try await mark(three[1])
        try cut(at: 203)
        try cut(at: 5)
        let after = try await importPages()
        XCTAssertEqual(after.count, 5)
        XCTAssertEqual(after.map(\.isPrivate), [false, false, true, true, false])
        XCTAssertEqual(after[2].id, three[1].id)
    }

    func testAShorterGapGivesPrivateParts() async throws {
        try arrive([1, 2, 3, 10, 11, 12, 20, 21])
        let one = try await importPages()
        XCTAssertEqual(one.count, 1)
        try await mark(one[0])
        gap = 5_000
        let after = try await importPages()
        XCTAssertEqual(after.map(\.isPrivate), [true, true, true])
    }

    func testARecordingThatTakesPrivateAudioBecomesPrivate() async throws {
        gap = 5_000
        try arrive([1, 2, 3, 10, 11, 12, 100, 101])
        let three = try await importPages()
        XCTAssertEqual(three.count, 3)
        try await mark(three[1])
        gap = 60_000
        let longer = try await importPages()
        XCTAssertEqual(longer.map(\.isPrivate), [true, true, false], "the first one has the audio of the second one now")
    }

    func testLatePagesThatJoinTwoRecordings() async throws {
        gap = 5_000
        try arrive([1, 2, 20, 21])
        let two = try await importPages()
        XCTAssertEqual(two.count, 2)
        try await mark(two[1])
        try arrive(3...19)
        let after = try await importPages()
        XCTAssertTrue(after[0].isPrivate)
    }

    /// Without this, the first part changes, nothing private holds the rest any more, and the next import shares it.
    func testACutThatFailsHalfwayKeepsTheMark() async throws {
        try arrive(1...10)
        let one = try await importPages()
        try await mark(one[0])
        try cut(at: 5)
        createFails = true
        let failed = try await importPages()
        XCTAssertEqual(failed.map(\.mediaRelativePath), one.map(\.mediaRelativePath), "it keeps all of its audio until the new part exists")
        createFails = false
        let after = try await importPages()
        XCTAssertEqual(after.map(\.isPrivate), [true, true])
        XCTAssertNotEqual(after[0].mediaRelativePath, one[0].mediaRelativePath)
    }

    func testAFailedCutOfASharedRecordingIsAsBefore() async throws {
        try arrive(1...10)
        let one = try await importPages()
        try cut(at: 5)
        createFails = true
        let failed = try await importPages()
        XCTAssertNotEqual(failed[0].mediaRelativePath, one[0].mediaRelativePath)
    }

    func testAMarkSetWhileTheImportRunsCounts() async throws {
        try arrive(1...10)
        let one = try await importPages()
        try cut(at: 5)
        let after = try await importPages { try await self.mark(one[0]) }
        XCTAssertEqual(after.map(\.isPrivate), [true, true])
    }

    /// The owner decided about the joined recording. New speech at its end does not change that.
    func testAMarkThatTheOwnerRemovedDoesNotComeBack() async throws {
        gap = 5_000
        try arrive([1, 2, 10, 11])
        let two = try await importPages()
        try await mark(two[1])
        gap = 60_000
        let joined = try await importPages()
        XCTAssertTrue(joined[0].isPrivate)
        try await mark(joined[0], false)
        try arrive([12, 13])
        let grown = try await importPages()
        XCTAssertNotEqual(grown[0].mediaRelativePath, joined[0].mediaRelativePath)
        XCTAssertFalse(grown[0].isPrivate)
    }

    /// The first new part takes the mark from the second one, and the second one from the third one.
    func testTheAudioIsGivenBeforeItsOwnerChanges() async throws {
        gap = 5_000
        try arrive([1, 2, 3, 20, 21, 22, 23, 40, 41])
        let three = try await importPages()
        XCTAssertEqual(three.count, 3)
        try await mark(three[1])
        try cut(at: 22)
        try arrive(4...19)
        try arrive(24...39)
        // 1...21 is the first one, and 22...41 the third one: the second one gives audio to both.
        let after = try await importPages()
        XCTAssertEqual(after.map(\.isPrivate), [true, true, true])
    }

    func testAMarkOnALeftoverRowAlsoMarksTheRecordingWithItsAudio() async throws {
        gap = 5_000
        try arrive([1, 2, 10, 11])
        let two = try await importPages()
        gap = 60_000
        let joined = try await importPages()
        XCTAssertEqual(joined.map(\.isPrivate), [false, false])
        let change = PhoneChange(recordingID: two[1].id, seenUpdatedAt: two[1].updatedAt, edit: .privateMark(true, on: two[1]))
        let answer = try await PhoneChangeLog(store: store, libraryFolder: root).apply([change]) { _ in .failed("no") }
        XCTAssertEqual(answer.map(\.result), [.applied])
        var now = await store.recordings()
        XCTAssertEqual(now.map(\.isPrivate), [true, true])
        for recording in now { try await store.setPrivate(false, id: recording.id, root: root) }
        now = await store.recordings()
        XCTAssertEqual(now.map(\.isPrivate), [false, false])
        try await store.setPrivate(true, id: two[1].id, root: root)
        now = await store.recordings()
        XCTAssertEqual(now.map(\.isPrivate), [true, true])
    }

    func testThePartsOfTheTextKeepAMarkOfTheirOwn() throws {
        var whole = LibraryRecording(title: "a", source: .imported, tags: ["x"]), part = LibraryRecording(title: "b", source: .imported)
        part.setPrivate(true)
        var parts = [whole, part]
        try parts.divideText(cutAt: [TranscriptCut(time: 5, audioOffset: 5)])
        XCTAssertEqual(parts.map(\.isPrivate), [false, true])
        XCTAssertEqual(parts.map(\.visibleTags), [["x"], ["x"]])
        whole.setPrivate(true)
        parts = [whole, LibraryRecording(title: "b", source: .imported)]
        try parts.divideText(cutAt: [TranscriptCut(time: 5, audioOffset: 5)])
        XCTAssertEqual(parts.map(\.isPrivate), [true, true])
    }
}
