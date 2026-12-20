import Domain
import Foundation
import XCTest
@testable import PendantKit

/// Uploads of the iPhone that arrive in another order than the pages were recorded.
final class LatePagesTests: XCTestCase {
    private static let base: UInt64 = 1_760_000_000_000
    private var root: URL!
    private var store: LocalLibraryStore!
    private var ledger: PendantPageLedger!
    private var log: PhoneChangeLog!
    private var packets: [Data] = []
    private var lastReport: PendantLibrarySyncReport!
    private var leftoversWait = false
    private let now = Date()
    private let gap: UInt64 = 120_000

    private var vaultURL: URL { root.appendingPathComponent("RawPageVault", isDirectory: true) }
    private var merges: MergedRecordings { MergedRecordings(root: root) }
    private var registry: DeletedEncounterRegistry { DeletedEncounterRegistry(fileURL: root.appendingPathComponent("deleted-pendant-encounters.json")) }

    override func setUp() async throws {
        root = try PageFixtures.makeRoot("LatePages")
        store = try LocalLibraryStore(rootURL: root)
        ledger = try PendantPageLedger.shared(rootURL: vaultURL)
        log = PhoneChangeLog(store: store, libraryFolder: root)
        packets = try PageFixtures.encodedPackets(frameSizes: (0..<400).map { $0.isMultiple(of: 2) ? 320 : 640 })
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private func id(_ n: Int) -> PendantPageIdentity { PendantPageIdentity(deviceID: "d", sessionID: "1", runID: "1", sequence: n, pageIndex: n) }

    /// Page `n` was recorded `n` seconds after the first one, and arrives at `minutes` from now.
    private func arrive(_ pages: Int..., at minutes: Double = 0) throws {
        for n in pages {
            _ = try ledger.ingest(PageFixtures.flashPage(timestamp: Self.base + UInt64(n) * 1_000, opus: packets[n]), for: id(n), receivedAt: now.addingTimeInterval(minutes * 60))
        }
    }

    private func pages() async -> PendantLibraryPages {
        PendantLibraryPages(vaultRootURL: vaultURL, encounterGapMilliseconds: gap, boundaries: ConversationBoundaries(fileURL: root.appendingPathComponent("conversation-boundaries.json")),
                            deleted: registry, library: await store.recordings())
    }

    /// The import of the app, without the parts that need the app.
    @discardableResult
    private func importPages(at minutes: Double = 0) async throws -> [LibraryRecording] {
        func date(_ milliseconds: UInt64) -> Date { Date(timeIntervalSince1970: Double(milliseconds) / 1_000) }
        let time = now.addingTimeInterval(minutes * 60), context = await pages()
        lastReport = try context.pipeline().describeForLibrary(waitingAt: time)
        for session in lastReport.exportedSessions {
            let path = session.mediaRelativePath
            let anchors = session.pageOffsets.map { ClockAnchor(audioOffset: $0.startSeconds, wallTime: date($0.timestampMilliseconds!)) }
            switch session.target(in: await store.recordings(), startedAt: session.earliestTimestampMilliseconds.map(date)) {
            case .existing(let first, let leftovers):
                if first.mediaRelativePath != path {
                    try await store.update(id: first.id) {
                        ($0.pendantEncounterKey, $0.mediaRelativePath, $0.clockAnchors, $0.processingState) = (session.encounterKey, path, anchors, .captured)
                    }
                }
                let ids = MergedRecordings.unnoted(leftovers, into: first.id, entries: try merges.entries)
                if !ids.isEmpty { try merges.addAll(ids, into: first.id) }
                leftoversWait = await LateLeftovers(store: store, log: log).remove(leftovers, into: first.id, in: session, pages: context).waits
            case .nothingToDo: break
            case .new:
                try await store.create(LibraryRecording(title: "Pendant recording", source: .pendant(deviceName: "Pendant"), mediaRelativePath: path,
                                                        startedAt: date(session.earliestTimestampMilliseconds!), endedAt: date(session.latestTimestampMilliseconds!),
                                                        createdAt: time, clockAnchors: anchors, pendantEncounterKey: session.encounterKey))
            }
        }
        return await store.recordings()
    }

    private var imported: Int? { ImportedPages(lastReport.seenPages).highest["1/1"] }

    func testPagesAfterAMissingOneWait() async throws {
        try arrive(1, 3)
        let first = try await importPages()
        XCTAssertEqual(first.count, 1)
        XCTAssertEqual(imported, 1, "the iPhone shows page 3 as waiting")
        XCTAssertEqual(try XCTUnwrap(lastReport.nextLook).timeIntervalSince(now), LatePages.limit, accuracy: 1)
        try arrive(2, at: 1)
        let second = try await importPages(at: 1)
        XCTAssertEqual(second.map(\.id), first.map(\.id))
        XCTAssertEqual(imported, 3)
        XCTAssertNil(lastReport.nextLook)
        XCTAssertEqual(try merges.entries.count, 0)
    }

    func testAPageThatNeverComesHoldsNothingForEver() async throws {
        try arrive(1, 3)
        try await importPages()
        try arrive(4, 5, at: 20)
        try await importPages(at: 20)
        XCTAssertEqual(imported, 1)
        let all = try await importPages(at: 31)
        XCTAssertEqual(all.count, 1)
        XCTAssertEqual(imported, 5)
        XCTAssertNil(lastReport.nextLook)
        // Later pages of the same row do not wait again.
        try arrive(6, at: 32)
        try await importPages(at: 32)
        XCTAssertEqual(imported, 6)
    }

    /// Page 1 and page 200 are too far apart for one recording, until the pages between them come.
    private func makeTwoRows() async throws -> [LibraryRecording] {
        try arrive(1, 200)
        try await importPages()
        let two = try await importPages(at: 31).sorted { $0.startedAt < $1.startedAt }
        XCTAssertEqual(two.count, 2)
        return two
    }
    private func arriveBetween() throws { for n in 2..<200 { try arrive(n, at: 40) } }
    /// The import after the pages between them came, and the next one after the new transcription.
    private func importAndTranscribe(_ id: UUID) async throws -> [LibraryRecording] {
        try await importPages(at: 40)
        try await store.update(id: id) { $0.processingState = .ready }
        return try await importPages(at: 41)
    }

    /// Until the first row has its new text, the text of the second one is nowhere else.
    func testALeftoverRowStaysUntilTheNewTextIsThere() async throws {
        let two = try await makeTwoRows()
        try arriveBetween()
        let before = try await importPages(at: 40)
        XCTAssertEqual(before.count, 2)
        XCTAssertTrue(leftoversWait)
        try await store.update(id: two[0].id) { $0.processingState = .failed }
        let failed = try await importPages(at: 41)
        XCTAssertEqual(failed.count, 2)
        XCTAssertFalse(leftoversWait, "it is not tried again by itself")
        try await store.update(id: two[0].id) { $0.processingState = .ready }
        let after = try await importPages(at: 42)
        XCTAssertEqual(after.map(\.id), [two[0].id])
    }

    func testALeftoverRowThatNobodyChangedGoes() async throws {
        let two = try await makeTwoRows()
        try await store.update(id: two[1].id) {
            $0.title = "From the summary"
            $0.generatedArtifacts = [LibraryGeneratedArtifact(kind: "summary · x", text: "s")]
            $0.actionItems = [ActionItem(text: "t")]
            $0.speakerNames = ["Speaker 1": "A"]
            $0.guessedSpeakerLabels = ["Speaker 1"]
        }
        await log.noteGeneratedTitle("From the summary", of: two[1].id)
        try arriveBetween()
        let one = try await importAndTranscribe(two[0].id)
        XCTAssertEqual(one.map(\.id), [two[0].id])
        XCTAssertEqual(ledger.recordCount, 200, "no page goes")
        XCTAssertTrue(registry.pages.isEmpty)
        let again = try await importPages(at: 42)
        XCTAssertEqual(again.map(\.id), [two[0].id])
    }

    func testALeftoverRowThatAPersonChangedStays() async throws {
        let edits: [@Sendable (inout LibraryRecording) -> Void] = [
            { $0.title = "Typed" }, { $0.notes = "n" }, { $0.tags = ["t"] }, { $0.speakerNames = ["Speaker 1": "A"] },
            { $0.hiddenSegmentIDs = [UUID()] }, { $0.skipTranscription = true },
            { $0.actionItems = [ActionItem(text: "t", state: .completed)] }, { $0.actionItems = [ActionItem(text: "t", editedFrom: "u")] },
            { $0.generatedArtifacts = [LibraryGeneratedArtifact(kind: "rewrite", text: "s")] }
        ]
        let untouched = LibraryRecording(title: "Pendant recording", source: .pendant(deviceName: "P"))
        XCTAssertTrue(untouched.isAsImported(generatedTitle: ""))
        for (number, edit) in edits.enumerated() {
            var changed = untouched
            edit(&changed)
            XCTAssertFalse(changed.isAsImported(generatedTitle: ""), "\(number)")
        }

        let two = try await makeTwoRows()
        try await store.update(id: two[1].id) { $0.notes = "Mine" }
        try arriveBetween()
        let after = try await importAndTranscribe(two[0].id)
        XCTAssertEqual(after.count, 2)
        XCTAssertEqual(after.first { $0.id == two[1].id }?.notes, "Mine")
        XCTAssertEqual(try merges.entries.map(\.id), [two[1].id])
    }

    func testARowWithAnotherEditOnTheMacStays() async throws {
        let two = try await makeTwoRows()
        await log.noteOtherMacEdit(of: two[1].id)
        try arriveBetween()
        let after = try await importAndTranscribe(two[0].id)
        XCTAssertEqual(after.count, 2)
    }

    /// A person joined two conversations. No page came late, so the rows are left to the code that joins them.
    func testARowThatWasNotTooEarlyStays() async throws {
        try arrive(1, 200, at: -100)
        for n in 2..<200 { try arrive(n, at: -100) }
        let one = try await importPages(at: -90)
        XCTAssertEqual(one.count, 1)
        let path = try XCTUnwrap(lastReport.exportedSessions.first)
        let pipeline = try await pages().pipeline()
        var other = one[0]
        other.createdAt = now
        XCTAssertEqual(pipeline.madeTooEarly([other], in: path.pageKeys), [])
    }

    /// Its audio is in the first row already, so this delete would not delete the speech.
    func testADeleteOfARowThatWaitsAsks() async throws {
        let two = try await makeTwoRows()
        try arriveBetween()
        try await importPages(at: 40)
        let found = await store.recording(id: two[1].id)
        let row = try XCTUnwrap(found, "it waits for the new text")
        let delete = PhoneChange(recordingID: row.id, edit: .delete(seenUpdatedAt: row.updatedAt, seenEndedAt: nil))
        let answer = try await log.apply([delete]) { _ in XCTFail("deleted"); return .done(nil) }
        XCTAssertEqual(answer.map(\.result), [.needsDecision])
        XCTAssertTrue(answer[0].message?.contains("is a part of") == true)
        // Without the other recording it stands on its own again.
        try await store.delete(id: two[0].id)
        let alone = try await log.apply([delete]) { _ in .done(nil) }
        XCTAssertEqual(alone.map(\.result), [.applied])
    }

    /// The iPhone still shows the removed row and sends changes for it.
    func testChangesForARemovedRowGoToTheOther() async throws {
        let two = try await makeTwoRows()
        try arriveBetween()
        let left = try await importAndTranscribe(two[0].id)
        XCTAssertEqual(left.count, 1)
        try await store.update(id: two[0].id) { $0.title = "Kept"; $0.notes = "Old" }
        func change(_ edit: PhoneEdit) -> PhoneChange { PhoneChange(recordingID: two[1].id, madeAt: now, edit: edit) }
        let changes = [change(.title(old: "x", new: "Mine")), change(.notes(old: "", new: "My notes")), change(.tags(added: ["a"], removed: ["b"])),
                       change(.task(old: nil, new: ActionItem(text: "Call"))), change(.speakerName(label: "Speaker 1", old: nil, new: "Anna")),
                       change(.delete(seenUpdatedAt: two[1].updatedAt, seenEndedAt: nil))]
        let answers = try await log.apply(changes) { _ in XCTFail("deleted"); return .done(nil) }
        XCTAssertEqual(answers.map(\.result), [.merged, .merged, .merged, .merged, .merged, .needsDecision])
        XCTAssertTrue(answers.allSatisfy { $0.message?.contains("Kept") == true })
        let found = await store.recording(id: two[0].id)
        let kept = try XCTUnwrap(found)
        XCTAssertEqual(kept.title, "Kept")
        for text in ["Old", "Other title: Mine", "My notes", "Anna"] { XCTAssertTrue(kept.notes.contains(text), text) }
        XCTAssertEqual(kept.tags, ["a"])
        XCTAssertEqual(kept.actionItems.map(\.text), ["Call"])
        XCTAssertEqual(kept.speakerNames, [:], "the labels of another recording say nothing here")
    }

    func testHolesWithoutAVault() {
        func record(_ n: Int, _ minutes: Double) -> PendantPageRecord {
            PendantPageRecord(identity: id(n), rawPageHash: "", receivedAt: now.addingTimeInterval(minutes * 60), state: .verified, verification: .pending)
        }
        XCTAssertEqual(LatePages([record(1, 0), record(3, 0)], deleted: [2], now: now).held, [], "a deleted page is not missing")
        let old = LatePages([record(1, -900), record(5, -800), record(6, 0)], now: now)
        XCTAssertEqual(old.held, [], "an old hole")
        var two = LatePages([record(1, 0), record(3, -10), record(5, -5)], now: now)
        XCTAssertEqual(two.held, [id(3), id(5)])
        XCTAssertEqual(two.until.map { $0.timeIntervalSince(now) }, LatePages.limit - 600)
        two.release { _ in true }
        XCTAssertNil(two.until)
        XCTAssertEqual(LatePages([record(1, 0), record(3, 60)], now: now).held, [], "a clock that was wrong does not hold pages for ever")
    }
}
