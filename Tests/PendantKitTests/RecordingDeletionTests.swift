import Domain
import Foundation
import XCTest
@testable import PendantKit

/// Deletes against a real vault and a real library, with an import that follows the same steps as the app's.
final class RecordingDeletionTests: XCTestCase {
    private static let base: UInt64 = 1_700_000_000_000
    private var root: URL!
    private var store: LocalLibraryStore!
    private var ledger: PendantPageLedger!
    private var gap: UInt64 = 120_000
    private var packets: [Data] = []
    private var times: [Int: UInt64] = [:]

    private var registryURL: URL { root.appendingPathComponent("deleted-pendant-encounters.json") }
    private var boundariesURL: URL { root.appendingPathComponent("conversation-boundaries.json") }
    private var vaultURL: URL { root.appendingPathComponent("RawPageVault", isDirectory: true) }
    private var registry: DeletedEncounterRegistry { DeletedEncounterRegistry(fileURL: registryURL) }
    private var merges: MergedRecordings { MergedRecordings(root: root) }

    override func setUp() async throws {
        root = try PageFixtures.makeRoot("deletion")
        store = try LocalLibraryStore(rootURL: root)
        ledger = try PendantPageLedger.shared(rootURL: vaultURL)
        packets = try PageFixtures.encodedPackets(frameSizes: (0..<40).map { $0.isMultiple(of: 2) ? 320 : 640 })
        gap = 120_000
    }

    override func tearDown() async throws {
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        try? FileManager.default.removeItem(at: root)
    }

    private func id(_ n: Int) -> PendantPageIdentity { PendantPageIdentity(deviceID: "d", sessionID: "1", runID: "1", sequence: n, pageIndex: n) }

    /// The pendant sends page `n`, recorded at `seconds`.
    private func send(_ n: Int, at seconds: Double, silent: Bool = false, packet: Int? = nil, receivedAt: Date = Date().addingTimeInterval(-3 * 86_400)) throws {
        let time = Self.base + UInt64(seconds * 1_000)
        _ = try ledger.ingest(silent ? PageFixtures.silentPage(timestamp: time) : PageFixtures.flashPage(timestamp: time, opus: packets[packet ?? n]),
                              for: id(n), receivedAt: receivedAt)
    }

    private func context() async -> PendantLibraryPages {
        PendantLibraryPages(vaultRootURL: vaultURL, encounterGapMilliseconds: gap, boundaries: ConversationBoundaries(fileURL: boundariesURL),
                            deleted: registry, library: await store.recordings())
    }

    /// The import of the app, without the parts that need the app. Returns the recordings in time order.
    @discardableResult
    private func sync() async throws -> [LibraryRecording] {
        var pages = await context()
        try pages.deleted.insert(try pages.pipeline().unnotedPagesOfDeletedAudio())
        let pipeline = try pages.pipeline()
        try pipeline.removeDeletedPages(receivedBefore: Date().addingTimeInterval(-86_400))
        for session in pipeline.describeForLibrary().exportedSessions {
            let path = session.mediaRelativePath
            let anchors = session.pageOffsets.map { ClockAnchor(audioOffset: $0.startSeconds, wallTime: date($0.timestampMilliseconds!)) }
            switch session.target(in: await store.recordings(), startedAt: session.earliestTimestampMilliseconds.map(date)) {
            case .existing(let first, let leftovers):
                if first.mediaRelativePath != path {
                    try await store.update(id: first.id) {
                        $0.pendantEncounterKey = session.encounterKey
                        $0.mediaRelativePath = path
                        $0.clockAnchors = anchors
                        $0.endedAt = date(session.latestTimestampMilliseconds!)
                    }
                }
                let ids = MergedRecordings.unnoted(leftovers, into: first.id, entries: try merges.entries)
                if !ids.isEmpty { try merges.addAll(ids, into: first.id) }
            case .nothingToDo: break
            case .new:
                try await store.create(LibraryRecording(
                    title: "r", source: .pendant(deviceName: "P"), mediaRelativePath: path, startedAt: date(session.earliestTimestampMilliseconds!),
                    endedAt: date(session.latestTimestampMilliseconds!), clockAnchors: anchors, pendantEncounterKey: session.encounterKey))
            }
        }
        return await library()
    }

    private func date(_ milliseconds: UInt64) -> Date { Date(timeIntervalSince1970: Double(milliseconds) / 1_000) }
    private func library() async -> [LibraryRecording] { await store.recordings().sorted { $0.startedAt < $1.startedAt } }

    @discardableResult
    private func delete(_ recordings: [LibraryRecording], part: RecordingDeletion.Part = .recording, expecting: [PendantPageIdentity]? = nil, purge: Bool = true) async throws -> RecordingDeletion.Report {
        let before = await context()
        let result = await RecordingDeletion(store: store).delete(recordings.map(\.id), part: part, expecting: expecting, deleted: before.deleted, pipeline: try before.pipeline())
        if purge { try await context().pipeline().removeDeletedPages() }
        return result.report
    }

    private var stored: [Int] { ledger.records.map(\.identity.sequence).sorted() }
    private var noted: [Int] { registry.pages.map(\.identity.sequence).sorted() }

    /// The pages each recording holds.
    private func held() async throws -> [[Int]] {
        let map = try await context().pipeline().pageMap()
        return await library().filter { $0.mediaRelativePath != nil }.map { recording in
            guard case .exact(let pages) = map.pages(of: recording) else { return [-1] }
            return pages.map(\.identity.sequence)
        }
    }

    // MARK: - The two probes of the review

    func testDeletingALeftoverOfAMergeRemovesNoPage() async throws {
        for (n, t) in [0.0, 1, 600, 601].enumerated() { try send(n, at: t) }
        let two = try await sync()
        XCTAssertEqual(two.count, 2)
        var boundaries = ConversationBoundaries(fileURL: boundariesURL)
        try boundaries.join(at: [id(2).stableKey])
        let after = try await sync() // the app stops before it deletes the second row
        let owned = try await held()
        XCTAssertEqual(owned, [[0, 1, 2, 3], [2, 3]])
        XCTAssertEqual(try merges.entries.map(\.id), [after[1].id])
        XCTAssertEqual(try merges.entries.map(\.into), [after[0].id])

        let report = try await delete([after[1]])
        XCTAssertNil(report.message(for: .recording))
        XCTAssertEqual(stored, [0, 1, 2, 3])
        XCTAssertEqual(noted, [])
        let left = try await sync()
        XCTAssertEqual(left.map(\.id), [after[0].id])
        XCTAssertEqual(stored, [0, 1, 2, 3])
    }

    func testSpeechSoonAfterADeletedClipIsANewRecordingAndStays() async throws {
        try send(0, at: 0); try send(1, at: 1)
        let clip = try await sync()
        try await delete(clip)
        XCTAssertEqual(stored, [])
        // 30 seconds later, inside the gap. The pendant also sends the old pages again.
        try send(2, at: 31); try send(3, at: 32); try send(0, at: 0); try send(1, at: 1)
        let after = try await sync()
        XCTAssertEqual(after.count, 1)
        XCTAssertFalse(clip.map(\.id).contains(after[0].id))
        XCTAssertEqual(after[0].startedAt, date(Self.base + 31_000))
        XCTAssertEqual(stored, [2, 3], "the cleanup takes the deleted pages and nothing else")
    }

    // MARK: - Pages of the last import

    func testDeletingWhileTheRecordingGrowsKeepsThePagesThatWereNotShown() async throws {
        for n in 0..<3 { try send(n, at: Double(n)) }
        let shown = try await sync()
        for n in 3..<6 { try send(n, at: Double(n)) }
        try await delete(shown)
        XCTAssertEqual(stored, [3, 4, 5])
        let after = try await sync()
        XCTAssertEqual(after.count, 1)
        let owned = try await held()
        XCTAssertEqual(owned, [[3, 4, 5]])
    }

    func testALatePageInTheMiddleIsNotDeletedWithTheRecording() async throws {
        for n in [0, 1, 3, 4] { try send(n, at: Double(n)) }
        try send(5, at: 4.5, silent: true)
        let shown = try await sync()
        try send(2, at: 2) // the archive ID does not fit any more; the anchors still name every page with sound
        try await delete(shown)
        XCTAssertEqual(noted, [0, 1, 3, 4])
        XCTAssertEqual(stored, [2, 5])
        let after = try await sync()
        let owned = try await held()
        XCTAssertEqual(after.count, 1)
        XCTAssertEqual(owned, [[2]])
    }

    func testWithoutCertaintyNoPageIsRemovedOrSkippedAndTheUserIsTold() async throws {
        for n in [0, 1, 3] { try send(n, at: Double(n)) }
        var shown = try await sync()[0]
        shown = try await store.update(id: shown.id) { $0.clockAnchors = [] }
        try send(2, at: 2)
        let audio = try await delete([shown], part: .audioOnly)
        XCTAssertEqual(audio.failed, [shown.id])
        XCTAssertNotNil(audio.message(for: .audioOnly))
        let kept = await library()
        XCTAssertNotNil(kept[0].mediaRelativePath)

        let report = try await delete([shown])
        XCTAssertEqual(report.pagesKept, [shown.id])
        XCTAssertNotNil(report.message(for: .recording))
        XCTAssertEqual(stored, [0, 1, 2, 3])
        XCTAssertEqual(noted, [])
        let after = try await sync()
        XCTAssertEqual(after.count, 1, "the audio comes back; it is never hidden")
    }

    /// Its audio could come back as a new recording, and that one would not be Private.
    func testAPrivateRecordingIsNotDeletedWhileItsAudioCanComeBack() async throws {
        for n in [0, 1, 3] { try send(n, at: Double(n)) }
        var shown = try await sync()[0]
        shown = try await store.update(id: shown.id) { $0.clockAnchors = []; $0.setPrivate(true) }
        try send(2, at: 2)
        let report = try await delete([shown])
        XCTAssertEqual(report.failed, [shown.id])
        XCTAssertTrue(try XCTUnwrap(report.message(for: .recording)).contains("turn off Private"))
        let left = await library()
        XCTAssertEqual(left.map(\.isPrivate), [true])
        let open = try await store.update(id: shown.id) { $0.setPrivate(false) }
        let second = try await delete([open])
        XCTAssertEqual(second.done, [shown.id])
    }

    func testPagesThatAnUnclearRecordingMayHoldAreKept() async throws {
        for (n, t) in [0.0, 1, 600, 601].enumerated() { try send(n, at: t) }
        let two = try await sync()
        // The second one claims the same time and cannot be matched.
        try await store.update(id: two[1].id) {
            $0.clockAnchors = []; $0.mediaRelativePath = "PendantAudio/pendant-000000000000000000000000.wav.export/audio.wav"
            $0.startedAt = two[0].startedAt
        }
        let report = try await delete([two[0]])
        XCTAssertEqual(stored, [0, 1, 2, 3])
        XCTAssertEqual(report.pagesKept, [two[0].id])
    }

    // MARK: - Cuts, merges and the gap

    func testTheMiddleOfThreePiecesGoesAndNothingJoinsAcrossIt() async throws {
        for n in 0..<6 { try send(n, at: Double(n)) }
        try await sync()
        var boundaries = ConversationBoundaries(fileURL: boundariesURL)
        try boundaries.split(at: [id(2).stableKey, id(4).stableKey])
        let pieces = try await sync()
        XCTAssertEqual(pieces.count, 3)
        try await delete([pieces[1]])
        XCTAssertEqual(stored, [0, 1, 4, 5])
        for n in 0..<6 { try send(n, at: Double(n)) } // everything again
        // Even when the user's cuts are gone, and with any gap.
        try FileManager.default.removeItem(at: boundariesURL)
        try FileManager.default.removeItem(at: boundariesURL.appendingPathExtension("backup"))
        for minutes in [1, 60, 1] {
            gap = UInt64(minutes) * 60_000
            let after = try await sync()
            XCTAssertEqual(after.map(\.id), [pieces[0].id, pieces[2].id])
            let owned = try await held()
            XCTAssertEqual(owned, [[0, 1], [4, 5]])
        }
        try send(6, at: 6)
        try await sync()
        let owned = try await held()
        XCTAssertEqual(owned, [[0, 1], [4, 5, 6]])
    }

    func testDeletingTheMergedRecordingRemovesItAllOrLeavesTheLeftoverWhole() async throws {
        for (n, t) in [0.0, 1, 600, 601].enumerated() { try send(n, at: t) }
        try await sync()
        var boundaries = ConversationBoundaries(fileURL: boundariesURL)
        try boundaries.join(at: [id(2).stableKey])
        let after = try await sync()
        try await delete([after[0]]) // the leftover row is still there and holds its two pages
        XCTAssertEqual(stored, [2, 3])
        let left = try await sync()
        XCTAssertEqual(left.map(\.id), [after[1].id])
        try await delete(left)
        XCTAssertEqual(stored, [])
        XCTAssertEqual(noted, [0, 1, 2, 3])
    }

    func testBothAtOnceRemoveEveryPage() async throws {
        for (n, t) in [0.0, 1, 600, 601].enumerated() { try send(n, at: t) }
        try await sync()
        gap = 3_600_000
        let after = try await sync() // a longer gap joins them; the second row is left over
        XCTAssertEqual(after.count, 2)
        try await delete(after)
        XCTAssertEqual(stored, [])
        for (n, t) in [0.0, 1, 600, 601].enumerated() { try send(n, at: t) }
        let again = try await sync()
        XCTAssertEqual(again, [])
    }

    func testALeftoverGetsItsAudioBackAndCountsAgainWhenTheGapIsShorter() async throws {
        for (n, t) in [0.0, 1, 600, 601].enumerated() { try send(n, at: t) }
        let two = try await sync()
        gap = 3_600_000
        try await sync()
        let leftover = await library()[1]
        XCTAssertTrue(MergedRecordings.isMergedAway(leftover, entries: try merges.entries))
        // Its audio can still be made.
        let archive = try XCTUnwrap(VaultPageMap.archiveID(of: leftover))
        let export = try await context().pipeline().exportEncounter(archiveID: archive, wavRootURL: root.appendingPathComponent("PendantAudio"), encounterKey: leftover.pendantEncounterKey)
        XCTAssertEqual(export.manifest.wavByteCount, 44 + (320 + 640) * 2)
        gap = 120_000
        let after = try await sync()
        XCTAssertEqual(after.map(\.id), two.map(\.id))
        let owned = try await held()
        XCTAssertEqual(owned, [[0, 1], [2, 3]])
    }

    // MARK: - Only the audio

    func testDeletingOnlyTheAudioKeepsTheRowAndNewSpeechIsANewRecording() async throws {
        try send(0, at: 0); try send(1, at: 1)
        let shown = try await sync()
        let report = try await delete(shown, part: .audioOnly)
        XCTAssertEqual(report.done, [shown[0].id])
        XCTAssertEqual(stored, [])
        for n in 0..<4 { try send(n, at: Double(n)) }
        let after = try await sync()
        XCTAssertEqual(after.count, 2)
        XCTAssertNil(after[0].mediaRelativePath)
        let owned = try await held()
        XCTAssertEqual(owned, [[2, 3]])
    }

    func testAudioDeletedByTheOldVersionDoesNotComeBack() async throws {
        try send(0, at: 0); try send(1, at: 1)
        let shown = try await sync()
        try await store.removeMedia(id: shown[0].id) // the old version noted nothing
        for n in 0..<4 { try send(n, at: Double(n)) }
        try await sync()
        XCTAssertEqual(noted, [0, 1])
        let owned = try await held()
        XCTAssertEqual(owned, [[2, 3]])
    }

    // MARK: - Failures and stops between two steps

    func testInvalidBoundariesBlockReplayAndSharingUntilRestored() async throws {
        try send(0, at: 0)
        let rows = try await sync()
        let access = RecordingAccess(root: root)
        try access.require(rows)
        let prior = await context()
        try Data(#"{"version":99,"splitBefore":[],"joinBefore":[]}"#.utf8).write(to: boundariesURL)
        XCTAssertThrowsError(try prior.validateHistory())
        for _ in 0..<2 {
            let fresh = await context()
            XCTAssertEqual(fresh.boundaries.historyProblem, .unsupportedVersion)
            XCTAssertThrowsError(try fresh.pipeline())
            XCTAssertThrowsError(try access.require(rows))
            XCTAssertEqual(stored, [0])
        }
        try Data(#"{"splitBefore":[],"joinBefore":[]}"#.utf8).write(to: boundariesURL)
        try access.require(rows)
    }

    func testCorruptHistoryStopsReplayAndPurgeUntilRestored() async throws {
        try send(0, at: 0)
        let rows = try await sync()
        try await delete(rows, purge: false)
        let prior = await context()
        let pipeline = try prior.pipeline()
        let good = try Data(contentsOf: registryURL)
        try Data("{".utf8).write(to: registryURL)
        XCTAssertThrowsError(try prior.pipeline())
        XCTAssertThrowsError(try pipeline.removeDeletedPages())
        for _ in 0..<2 {
            let fresh = await context()
            XCTAssertThrowsError(try fresh.pipeline())
            XCTAssertEqual(stored, [0])
            XCTAssertTrue(fresh.library.isEmpty)
        }
        try good.write(to: registryURL)
        let after = try await sync()
        XCTAssertTrue(after.isEmpty)
        XCTAssertTrue(stored.isEmpty)
    }

    func testWhenTheListCannotBeSavedNothingIsDeleted() async throws {
        try send(0, at: 0)
        let shown = try await sync()
        let unwritable = DeletedEncounterRegistry(fileURL: root.appendingPathComponent("missing/list.json"))
        let result = await RecordingDeletion(store: store).delete(shown.map(\.id), part: .recording, deleted: unwritable, pipeline: try await context().pipeline())
        let report = result.report
        XCTAssertTrue(result.deleted.isEmpty)
        try await context().pipeline().removeDeletedPages()
        XCTAssertEqual(report.problem, RecordingDeletion.registryProblem)
        XCTAssertEqual(stored, [0])
        let left = await library()
        XCTAssertEqual(left.map(\.id), shown.map(\.id))
    }

    func testWhenTheRowCannotBeDeletedItsPagesAreTakenOutOfTheListAgain() async throws {
        for (n, t) in [0.0, 1, 600, 601].enumerated() { try send(n, at: t) }
        let two = try await sync()
        try await delete([two[1]])
        XCTAssertEqual(noted, [2, 3])
        let audio = root.appendingPathComponent(try XCTUnwrap(two[0].mediaRelativePath))
        try FileManager.default.createDirectory(at: audio.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: audio)
        try Data("not a folder".utf8).write(to: root.appendingPathComponent(".trash"))
        let report = try await delete([two[0]])
        XCTAssertEqual(report.failed, [two[0].id])
        XCTAssertNotNil(report.message(for: .recording))
        XCTAssertEqual(noted, [2, 3], "only what this delete added is taken out")
        XCTAssertEqual(stored, [0, 1])
    }

    func testAStopAfterThePagesAreNotedKeepsTheRecordingWhole() async throws {
        for n in 0..<2 { try send(n, at: Double(n)) }
        let shown = try await sync()
        var registry = registry
        try registry.insert((0..<2).map { DeletedPage(identity: id($0), time: Self.base + UInt64($0) * 1_000) })
        // The row was not deleted. The recording goes on as before, also after the cleanup, and can grow.
        try send(2, at: 2)
        let after = try await sync()
        XCTAssertEqual(after.map(\.id), shown.map(\.id))
        XCTAssertEqual(stored, [0, 1, 2])
        let owned = try await held()
        XCTAssertEqual(owned, [[0, 1, 2]])
        try await delete(after)
        XCTAssertEqual(stored, [])
    }

    func testAStopBeforeThePagesLeaveTheVaultIsFinishedByTheCleanup() async throws {
        for n in 0..<2 { try send(n, at: Double(n)) }
        try send(2, at: 2, receivedAt: Date())
        let shown = try await sync()
        try await delete(shown, purge: false)
        XCTAssertEqual(stored, [0, 1, 2])
        let after = try await sync()
        XCTAssertEqual(after, [])
        XCTAssertEqual(stored, [2], "a page the Mac got less than a day ago waits")
    }

    func testOneKeyOfTheOldListIsOnePage() async throws {
        for n in 0..<3 { try send(n, at: Double(n)) }
        try JSONEncoder().encode([id(0).stableKey]).write(to: registryURL)
        try await sync()
        let owned = try await held()
        XCTAssertEqual(owned, [[1, 2]])
        XCTAssertEqual(stored, [1, 2])
    }

    func testAFailedPageIsNeverRemoved() async throws {
        for n in 0..<3 { try send(n, at: Double(n)) }
        try ledger.markFailed(id(1), reason: "damaged")
        let shown = try await sync()
        try await delete(shown)
        XCTAssertEqual(stored, [1], "the user never saw it")
    }

    func testARecordingFromTheMacHasNoPages() async throws {
        try send(0, at: 0)
        try await sync()
        let mac = LibraryRecording(title: "m", source: .systemAudio)
        try await store.create(mac)
        let result = await RecordingDeletion(store: store).delete([mac.id], part: .recording, deleted: registry, pipeline: nil)
        XCTAssertEqual(result.report.done, [mac.id])
        let left = await library()
        let refused = await RecordingDeletion(store: store).delete(left.map(\.id), part: .recording, deleted: registry, pipeline: nil)
        XCTAssertEqual(refused.report.problem, RecordingDeletion.vaultProblem)
        XCTAssertEqual(refused.report.done, [])
    }

    // MARK: - Merges

    func testTheEndOfAMergedTranscriptIsKnownWhenTheAudioIsExactlyTheParts() async throws {
        for (n, t) in [0.0, 1, 600, 601].enumerated() { try send(n, at: t) }
        let parts = try await sync()
        var boundaries = ConversationBoundaries(fileURL: boundariesURL)
        try boundaries.join(at: [id(2).stableKey])
        var joined = try await sync()[0]
        let seconds = Double(2 * (320 + 640)) / 16_000
        var fit = try await context().pipeline().fit(of: joined, joining: parts)
        XCTAssertEqual(fit, .same(seconds: seconds))
        try send(4, at: 602)
        joined = try await sync()[0]
        fit = try await context().pipeline().fit(of: joined, joining: parts)
        XCTAssertEqual(fit, .longer(transcribed: seconds))
        try send(5, at: 300)
        joined = try await sync()[0]
        fit = try await context().pipeline().fit(of: joined, joining: parts)
        XCTAssertEqual(fit, .different)
        var unclear = parts[1]
        unclear.clockAnchors = []
        unclear.mediaRelativePath = "PendantAudio/pendant-000000000000000000000000.wav.export/audio.wav"
        fit = try await context().pipeline().fit(of: joined, joining: [parts[0], unclear])
        XCTAssertEqual(fit, .unknown)
    }

    // MARK: - Pages without sound, and pages with a number that was used before

    func testASilentPageThatAnotherRecordingMayHaveStays() async throws {
        for (n, t) in [(0, 0.0), (1, 1), (2, 600), (4, 602)] { try send(n, at: t) }
        try send(3, at: 601, silent: true)
        try await sync()
        gap = 3_600_000
        try send(5, at: 601.5) // the second recording is left over, and only its clock anchors name its pages now
        let after = try await sync()
        XCTAssertEqual(after.count, 2)
        try await delete([after[0]])
        XCTAssertEqual(noted, [0, 1, 5])
        XCTAssertEqual(stored, [2, 3, 4], "the silent page may belong to the recording that is left")
    }

    func testNewAudioWithTheNumberOfADeletedPageIsImported() async throws {
        for n in 0..<2 { try send(n, at: Double(n)) }
        try await delete(try await sync())
        XCTAssertEqual(stored, [])
        for n in 0..<2 { try send(n, at: 5_000 + Double(n), packet: n + 10) }
        let after = try await sync()
        XCTAssertEqual(after.map(\.startedAt), [date(Self.base + 5_000_000)])
        XCTAssertEqual(stored, [0, 1])
        // Text only: the pages of its old audio are noted already, so the new ones are not taken for them.
        try await delete(after, part: .audioOnly)
        for n in 0..<2 { try send(n, at: 9_000 + Double(n), packet: n + 20) }
        let again = try await sync()
        XCTAssertEqual(again.count, 2)
        XCTAssertEqual(stored, [0, 1])
        try await delete([again[1]])
        for n in 0..<2 { try send(n, at: Double(n)) }
        try await sync()
        XCTAssertEqual(stored, [], "the first pages are still deleted")
    }

    // MARK: - Cut, delete and merge only what the user saw

    /// The steps of the app: import, find what the user saw, cut, import, delete the chosen piece. Without a time, from
    /// the start or to the end. `meanwhile` is what arrives between the cut and the import after it.
    private func deleteStretch(of old: LibraryRecording, from: Double?, to: Double?, importing: Bool = true, meanwhile: () throws -> Void = {}) async throws -> String? {
        if importing { try await sync() }
        let found = try await context().pipeline().stillShown(of: [old])
        guard let audio = found[0] else { return ShownAudio.changedProblem }
        guard let chosen = audio.pages(from: from, to: to) else { return audio.stretchProblem(from: from, to: to) }
        let cuts = audio.cuts(at: [from, to].compactMap { $0 }, atEnd: to == nil)
        var boundaries = ConversationBoundaries(fileURL: boundariesURL)
        try boundaries.split(at: cuts.map(\.pageKey))
        try meanwhile()
        let now = try await sync()
        let middle = from == nil ? now.first { $0.id == old.id } : now.first { $0.pendantEncounterKey == cuts[0].pageKey }
        return try await delete([try XCTUnwrap(middle)], expecting: chosen).message(for: .recording)
    }

    /// Pages of 0.04 seconds, so that a time in the audio says which page it is.
    private func usePagesOfEqualLength() throws { packets = try PageFixtures.encodedPackets(frameSizes: Array(repeating: 640, count: 40)) }

    func testAStretchIsExactlyThePagesOfTheChosenTime() async throws {
        try usePagesOfEqualLength()
        for n in 0..<6 { try send(n, at: Double(n)) }
        let shown = try await sync()[0]
        let problem = try await deleteStretch(of: shown, from: 0.09, to: 0.17)
        XCTAssertNil(problem)
        XCTAssertEqual(noted, [2, 3])
        XCTAssertEqual(stored, [0, 1, 4, 5])
    }

    func testALongerGapDoesNotMoveTheStretchIntoTheNeighbour() async throws {
        try usePagesOfEqualLength()
        // P from 10:00, and R 12 minutes later.
        for n in 0..<5 { try send(n, at: Double(n) * 60) }
        for n in 5..<10 { try send(n, at: 720 + Double(n - 5) * 60) }
        let two = try await sync()
        XCTAssertEqual(two.count, 2)
        gap = 600_000
        for importing in [false, true] {
            let problem = try await deleteStretch(of: two[1], from: 0.05, to: 0.09, importing: importing)
            XCTAssertNotNil(problem)
            XCTAssertEqual(noted, [])
            XCTAssertEqual(stored, Array(0..<10))
            XCTAssertFalse(FileManager.default.fileExists(atPath: boundariesURL.path), "no cut was made")
        }
    }

    func testAShorterGapStopsACut() async throws {
        try usePagesOfEqualLength()
        gap = 3_600_000
        for n in 0..<3 { try send(n, at: Double(n)) }
        for n in 3..<6 { try send(n, at: 600 + Double(n)) }
        let shown = try await sync()[0]
        gap = 120_000
        for importing in [false, true] {
            let problem = try await deleteStretch(of: shown, from: 0.05, to: 0.09, importing: importing)
            XCTAssertNotNil(problem)
            XCTAssertEqual(noted, [])
        }
    }

    func testLatePagesBeforeTheEndStopACut() async throws {
        try usePagesOfEqualLength()
        for (late, time) in [(20, 0.5), (21, 3.5)] {
            try? FileManager.default.removeItem(at: boundariesURL)
            try? FileManager.default.removeItem(at: boundariesURL.appendingPathExtension("backup"))
            for n in 0..<6 { try send(n, at: 1 + Double(n)) }
            let shown = try await sync()[0]
            try send(late, at: time)
            for importing in [false, true] {
                let problem = try await deleteStretch(of: shown, from: 0.05, to: 0.09, importing: importing)
                XCTAssertNotNil(problem, "page \(late)")
                XCTAssertEqual(noted, [], "page \(late)")
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: boundariesURL.path))
        }
    }

    // MARK: - Whole recordings, as the user saw them

    /// The steps of the app for whole recordings. `shown` is what the dialog had. `meanwhile` is what arrives between
    /// the cut and the import after it.
    private func deleteShown(_ shown: [LibraryRecording], part: RecordingDeletion.Part = .recording, meanwhile: () throws -> Void = {}) async throws -> RecordingDeletion.Report {
        let before = await context()
        let result = await RecordingDeletion(store: store).delete(shown.map(\.id), part: part, shown: shown, deleted: before.deleted, pipeline: try before.pipeline())
        var report = result.report
        for old in shown {
            guard let pages = report.grown[old.id] else { continue }
            let audio = try await context().pipeline().stillShown(of: [old])[0]
            var boundaries = ConversationBoundaries(fileURL: boundariesURL)
            try boundaries.split(at: try XCTUnwrap(audio).cuts(at: [], atEnd: true).map(\.pageKey))
            try meanwhile()
            try await sync()
            let second = try await delete([old], part: part, expecting: pages)
            report.done += second.done
            report.failed += second.failed
        }
        try await context().pipeline().removeDeletedPages()
        return report
    }

    func testAWholeRecordingThatDidNotGrowIsDeleted() async throws {
        for part in [RecordingDeletion.Part.recording, .audioOnly] {
            try? FileManager.default.removeItem(at: root)
            try await setUp()
            for n in 0..<3 { try send(n, at: Double(n)) }
            let shown = try await sync()
            let report = try await deleteShown(shown, part: part)
            XCTAssertEqual(report.done, [shown[0].id])
            XCTAssertNil(report.message(for: part))
            XCTAssertEqual(noted, [0, 1, 2])
            XCTAssertFalse(FileManager.default.fileExists(atPath: boundariesURL.path), "no cut was made")
        }
    }

    func testTheNewPagesOfAWholeRecordingStay() async throws {
        for part in [RecordingDeletion.Part.recording, .audioOnly] {
            try? FileManager.default.removeItem(at: root)
            try await setUp()
            for n in 0..<3 { try send(n, at: Double(n)) }
            let shown = try await sync()
            for n in 3..<5 { try send(n, at: Double(n)) }
            try await sync()
            let report = try await deleteShown(shown, part: part) { try self.send(5, at: 5) }
            XCTAssertEqual(report.done, [shown[0].id])
            XCTAssertNil(report.message(for: part))
            XCTAssertEqual(noted, [0, 1, 2])
            XCTAssertEqual(stored, [3, 4, 5])
            try await sync()
            let held = try await held()
            XCTAssertEqual(held, [[3, 4, 5]])
            let left = await library()
            XCTAssertEqual(left.contains { $0.id == shown[0].id && $0.mediaRelativePath == nil }, part == .audioOnly)
        }
    }

    func testNewSilentPagesOfAWholeRecordingStay() async throws {
        for n in 0..<3 { try send(n, at: Double(n)) }
        let shown = try await sync()
        try send(3, at: 3, silent: true)
        try await sync()
        let report = try await deleteShown(shown)
        XCTAssertEqual(report.done, [shown[0].id])
        XCTAssertEqual(noted, [0, 1, 2])
        XCTAssertEqual(stored, [3])
    }

    func testAWholeRecordingWithALatePageIsNotDeleted() async throws {
        for (part, late) in [(RecordingDeletion.Part.recording, 1.5), (.audioOnly, 1.5), (.recording, -1)] {
            try? FileManager.default.removeItem(at: root)
            try await setUp()
            for n in 0..<3 { try send(n, at: 10 + Double(n)) }
            let shown = try await sync()
            try send(3, at: 13); try send(20, at: 10 + late)
            try await sync()
            let report = try await deleteShown(shown, part: part)
            XCTAssertEqual(report.done, [])
            XCTAssertEqual(report.changed, [shown[0].id])
            XCTAssertEqual(report.message(for: part)?.contains("different now"), true)
            XCTAssertEqual(noted, [])
            XCTAssertEqual(stored, [0, 1, 2, 3, 20])
            let left = await library()
            XCTAssertNotNil(left.first?.mediaRelativePath)
        }
    }

    func testABulkDeleteGoesOnAfterAChangedRecording() async throws {
        for start in 0..<4 { for n in 0..<2 { try send(start * 4 + n, at: Double(start * 600 + n)) } }
        let shown = try await sync()
        XCTAssertEqual(shown.count, 4)
        try send(2, at: 2)                       // the first one grew
        try send(20, at: 600.5)                  // a late page in the second one
        try await sync()
        let report = try await deleteShown(Array(shown.prefix(3)))
        XCTAssertEqual(Set(report.done), [shown[0].id, shown[2].id])
        XCTAssertEqual(report.changed, [shown[1].id])
        XCTAssertEqual(noted, [0, 1, 8, 9])
        try await sync()
        let held = try await held()
        XCTAssertEqual(held, [[2], [4, 20, 5], [12, 13]])
    }

    func testAWholeRecordingJoinedWithAnotherIsNotDeleted() async throws {
        for (n, t) in [0.0, 1, 600, 601].enumerated() { try send(n, at: t) }
        let shown = try await sync()
        gap = 900_000
        try await sync()
        let first = try await deleteShown([shown[0]])
        XCTAssertEqual(first.changed, [shown[0].id])
        // The row of the second one is gone, as after a merge by the user. Its audio is in the first one.
        try await store.delete(id: shown[1].id)
        let second = try await deleteShown([shown[1]])
        XCTAssertEqual(second.changed, [shown[1].id])
        XCTAssertEqual(noted, [])
        // A recording that is really gone needs no message.
        try await store.delete(id: shown[0].id)
        let third = try await deleteShown([shown[0]])
        XCTAssertNil(third.message(for: .recording))
    }

    func testARecordingWithoutAKeyOrAnchors() async throws {
        func old() async throws -> LibraryRecording {
            try? FileManager.default.removeItem(at: root)
            try await setUp()
            for n in [0, 1, 3] { try send(n, at: Double(n)) }
            let row = try await sync()[0]
            return try await store.update(id: row.id) { $0.pendantEncounterKey = nil; $0.clockAnchors = [] }
        }
        var shown = try await old()
        var report = try await deleteShown([shown])
        XCTAssertEqual(report.done, [shown.id])
        XCTAssertEqual(noted, [0, 1, 3])

        shown = try await old()
        try send(4, at: 4)
        try await sync()
        report = try await deleteShown([shown])
        XCTAssertEqual(report.done, [shown.id])
        XCTAssertEqual(noted, [0, 1, 3])
        XCTAssertEqual(stored, [4])

        // Its pages are uncertain already, and no import has changed it: as before, the row goes and the pages stay.
        shown = try await old()
        try send(2, at: 2)
        report = try await deleteShown([shown])
        XCTAssertEqual(report.done, [shown.id])
        XCTAssertEqual(report.pagesKept, [shown.id])
        XCTAssertEqual(noted, [])
        XCTAssertEqual(stored, [0, 1, 2, 3])
    }

    func testTheSummaryThatTheUserSawStaysWhenOnlyTheAudioIsDeleted() {
        let seen = LibraryGeneratedArtifact(kind: "summary", text: "seen"), gone = LibraryGeneratedArtifact(kind: "summary", text: "gone")
        var shown = LibraryRecording(title: "r", source: .pendant(deviceName: "P"), startedAt: date(Self.base))
        shown.generatedArtifacts = [gone, seen]
        var whole = shown
        var edited = seen
        edited.text = "edited"
        whole.generatedArtifacts = [edited, LibraryGeneratedArtifact(kind: "summary", text: "of all the audio")]
        var piece = whole
        piece.generatedArtifacts = []
        piece.keepSummary(of: shown, from: whole)
        XCTAssertEqual(piece.generatedArtifacts.map(\.text), ["gone", "edited"])
    }

    // MARK: - A recording that still grows

    /// Pages 0 to 5 are what the user saw. 6 and 7 came before the delete, 8 and 9 between the cut and the delete.
    private func growAndDelete(from: Double?, to: Double?) async throws -> (problem: String?, held: [[Int]]) {
        try usePagesOfEqualLength()
        for n in 0..<6 { try send(n, at: Double(n)) }
        let old = try await sync()[0]
        for n in 6..<8 { try send(n, at: Double(n)) }
        let problem = try await deleteStretch(of: old, from: from, to: to) { for n in 8..<10 { try self.send(n, at: Double(n)) } }
        try await sync()
        return (problem, try await held())
    }

    func testAStretchInTheMiddleOfAGrowingRecording() async throws {
        let (problem, held) = try await growAndDelete(from: 0.09, to: 0.17)
        XCTAssertNil(problem)
        XCTAssertEqual(noted, [2, 3])
        XCTAssertEqual(held, [[0, 1], [4, 5, 6, 7, 8, 9]])
    }

    func testAStretchAtTheStartOfAGrowingRecording() async throws {
        let (problem, held) = try await growAndDelete(from: nil, to: 0.09)
        XCTAssertNil(problem)
        XCTAssertEqual(noted, [0, 1])
        XCTAssertEqual(held, [[2, 3, 4, 5, 6, 7, 8, 9]])
    }

    func testAStretchUpToTheOldEndLeavesTheNewPages() async throws {
        let (problem, held) = try await growAndDelete(from: 0.17, to: nil)
        XCTAssertNil(problem)
        XCTAssertEqual(noted, [4, 5])
        XCTAssertEqual(held, [[0, 1, 2, 3], [6, 7, 8, 9]])
    }

    func testTheWholeOldAudioLeavesTheNewPages() async throws {
        let (problem, held) = try await growAndDelete(from: nil, to: nil)
        XCTAssertNil(problem)
        XCTAssertEqual(noted, [0, 1, 2, 3, 4, 5])
        XCTAssertEqual(held, [[6, 7, 8, 9]])
    }

    func testNewPagesWithoutSoundAreNotDeletedWithTheEnd() async throws {
        try usePagesOfEqualLength()
        for n in 0..<3 { try send(n, at: Double(n)) }
        let old = try await sync()[0]
        try send(3, at: 3, silent: true)
        let audio = try await context().pipeline().stillShown(of: [old])[0]
        XCTAssertEqual(audio?.cuts(at: [], atEnd: true).map(\.hasSound), [false])
        let problem = try await deleteStretch(of: old, from: nil, to: nil)
        XCTAssertNil(problem)
        XCTAssertEqual(noted, [0, 1, 2])
        XCTAssertEqual(stored, [3])
    }

    func testNewPagesWithoutSoundLeaveTheTranscriptOfTheLastPiece() async throws {
        try usePagesOfEqualLength()
        for n in 0..<4 { try send(n, at: Double(n)) }
        let old = try await sync()[0]
        try send(4, at: 4, silent: true)
        try await sync()
        let found = try await context().pipeline().stillShown(of: [old])
        let audio = try XCTUnwrap(found[0])
        let cuts = audio.cuts(at: [0.09], atEnd: true)
        XCTAssertEqual(cuts.map(\.hasSound), [true, false])
        var boundaries = ConversationBoundaries(fileURL: boundariesURL)
        try boundaries.split(at: cuts.map(\.pageKey))
        var pieces = try await sync()
        XCTAssertEqual(pieces.count, 2)
        let shown = try await context().pipeline().stillShown(of: pieces)
        XCTAssertEqual(audio.transcripts(after: cuts, through: audio.seconds, pieces: shown).map(\.isComplete), [true, true])
        // Sound comes later: it goes to a recording of its own.
        try send(5, at: 5)
        pieces = try await sync()
        let held = try await held()
        XCTAssertEqual(held, [[0, 1], [2, 3], [4, 5]])
        XCTAssertEqual(pieces.last?.pendantEncounterKey, cuts.last?.pageKey)
    }

    func testGrowthAndALatePageInTheMiddleIsRefused() async throws {
        try usePagesOfEqualLength()
        for n in 0..<6 { try send(n, at: Double(n)) }
        let old = try await sync()[0]
        try send(6, at: 6); try send(20, at: 2.5)
        let problem = try await deleteStretch(of: old, from: 0.09, to: 0.17)
        XCTAssertEqual(problem, ShownAudio.changedProblem)
        XCTAssertEqual(noted, [])
    }

    func testGrowthAndAGapThatJoinsTheNeighboursIsRefused() async throws {
        try usePagesOfEqualLength()
        for n in 0..<3 { try send(n, at: Double(n)) }
        for n in 3..<6 { try send(n, at: 600 + Double(n)) }
        let two = try await sync()
        try send(6, at: 606)
        gap = 900_000
        // The second one starts in the first one now. The first one has only got longer, but with the audio of another
        // recording: a cut would give the transcript of that one away.
        for old in two {
            let problem = try await deleteStretch(of: old, from: nil, to: 0.09)
            XCTAssertEqual(problem, ShownAudio.changedProblem)
        }
        XCTAssertEqual(noted, [])
        let leftover = await library()[1]
        XCTAssertTrue(MergedRecordings.isMergedAway(leftover, entries: try merges.entries))
    }

    func testEachPieceOfAGrownRecordingKeepsWhatIsTranscribed() async throws {
        try usePagesOfEqualLength()
        for n in 0..<6 { try send(n, at: Double(n)) }
        let old = try await sync()[0]
        for n in 6..<8 { try send(n, at: Double(n)) }
        try await sync()
        let found = try await context().pipeline().stillShown(of: [old])
        let audio = try XCTUnwrap(found[0])
        func cut(at times: [Double], atEnd: Bool = false, through: Double?) async throws -> [ShownAudio.PieceTranscript] {
            let cuts = audio.cuts(at: times, atEnd: atEnd)
            XCTAssertEqual(cuts.count, times.count + (atEnd ? 1 : 0))
            var boundaries = ConversationBoundaries(fileURL: boundariesURL)
            try boundaries.split(at: cuts.map(\.pageKey))
            let pieces = try await context().pipeline().shownAudio(of: try await sync())
            try FileManager.default.removeItem(at: boundariesURL)
            try FileManager.default.removeItem(at: boundariesURL.appendingPathExtension("backup"))
            return audio.transcripts(after: cuts, through: through, pieces: pieces)
        }
        func check(_ found: [ShownAudio.PieceTranscript], _ wanted: [(Bool, Double?)], line: UInt = #line) {
            XCTAssertEqual(found.map(\.isComplete), wanted.map(\.0), line: line)
            XCTAssertEqual(found.map { $0.through.map { Int(($0 * 100).rounded()) } }, wanted.map { $0.1.map { Int(($0 * 100).rounded()) } }, line: line)
        }
        // Transcribed up to the end that the user saw: only the new part is still to do.
        check(try await cut(at: [0.09], through: 0.24), [(true, 0.08), (false, 0.16)])
        // The new part is a piece of its own.
        for id in await library().dropFirst().map(\.id) { try await store.delete(id: id) }
        check(try await cut(at: [], atEnd: true, through: 0.24), [(true, 0.24), (false, nil)])
        // All of it is transcribed, or nothing is.
        for id in await library().dropFirst().map(\.id) { try await store.delete(id: id) }
        check(try await cut(at: [0.09], through: 0.32), [(true, 0.08), (true, 0.24)])
        for id in await library().dropFirst().map(\.id) { try await store.delete(id: id) }
        check(try await cut(at: [0.09], through: nil), [(false, nil), (false, nil)])
        // A late page in a piece, which no line can name.
        let cuts = audio.cuts(at: [0.09])
        check(audio.transcripts(after: cuts, through: 0.24, pieces: [nil, nil]), [(false, nil), (false, nil)])
    }

    func testAMergeSaysWhenARecordingOnlyGrows() async throws {
        try usePagesOfEqualLength()
        for n in 0..<2 { try send(n, at: Double(n)) }
        for n in 2..<4 { try send(n, at: 600 + Double(n)) }
        let two = try await sync()
        func problem() async throws -> String? {
            let now = try await sync()
            return ShownAudio.mergeProblem(shown: two, now: now, audio: try await context().pipeline().stillShown(of: two))
        }
        var found = try await problem()
        XCTAssertNil(found)
        try send(4, at: 604)
        found = try await problem()
        XCTAssertEqual(found, "A selected recording is still growing. Wait until it ends, or disconnect the Pendant, then merge again.")
        try send(20, at: 0.5)
        found = try await problem()
        XCTAssertEqual(found, ShownAudio.changedProblem)
    }

    func testTheReasonWhyAStretchIsNoPiece() async throws {
        try usePagesOfEqualLength()
        try send(0, at: 0)
        func audio() async throws -> ShownAudio {
            let found = try await context().pipeline().shownAudio(of: try await sync())
            return try XCTUnwrap(found[0])
        }
        let one = try await audio()
        XCTAssertEqual(one.stretchProblem(from: nil, to: 0.02), "This recording has only one Pendant page with sound, and a page cannot be cut.")
        for n in 1..<4 { try send(n, at: Double(n)) }
        let four = try await audio()
        let first = "A cut cannot fall inside the first Pendant page with sound. Move the edge of the stretch to the start of the recording, or to a later time."
        XCTAssertEqual(four.stretchProblem(from: nil, to: 0.02), first)
        XCTAssertEqual(four.stretchProblem(from: 0.01, to: 0.09), first)
        XCTAssertEqual(four.stretchProblem(from: 0.05, to: 0.06), ShownAudio.shortProblem)
    }

    func testAPageThatComesIntoTheMiddlePieceDuringTheCutStopsTheDelete() async throws {
        try usePagesOfEqualLength()
        for n in 0..<6 { try send(n, at: Double(n)) }
        let shown = try await sync()[0]
        let problem = try await deleteStretch(of: shown, from: 0.09, to: 0.17) { try self.send(20, at: 2.5) }
        XCTAssertEqual(problem, RecordingDeletion.chosenPagesProblem)
        XCTAssertEqual(noted, [])
        let owned = try await held()
        XCTAssertEqual(owned, [[0, 1], [2, 20, 3], [4, 5]], "the cut is made, and everything is there")
    }

    /// The plan that the dialog shows, and the pages that the delete may take, are from the same page starts.
    func testTheCutBeforeNewPagesWorksWithAndWithoutSoundInThem() async throws {
        try usePagesOfEqualLength()
        for n in 0..<4 { try send(n, at: Double(n)) }
        let shown = try await sync()
        try send(4, at: 4, silent: true)
        for sound in [false, true] {
            if sound { try send(5, at: 5) }
            let found = try await context().pipeline().stillShown(of: shown)
            let audio = try XCTUnwrap(found[0])
            let cuts = audio.cuts(at: [0.09], atEnd: true)
            XCTAssertEqual(cuts.map(\.hasSound), [true, sound])
            let works = try await context().wouldCut(audio, at: cuts)
            XCTAssertTrue(works, "\(sound)")
        }
    }

    func testThePlanNamesThePagesThatGo() async throws {
        try usePagesOfEqualLength()
        for n in 0..<100 { try send(n, at: Double(n) * 0.04, packet: n % 40) }
        let shown = try await sync()[0]
        let found = try await context().pipeline().shownAudio(of: [shown])
        let audio = try XCTUnwrap(found[0])
        XCTAssertEqual(audio.stretch.pageStarts?.count, 100)
        let first = shown.wallClock(atOffset: 0)
        let outcome = shown.plan(for: DateInterval(start: first.addingTimeInterval(1.21), end: first.addingTimeInterval(2.83)), audio: audio.stretch)
        guard case .plan(let plan) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(plan.from, 1.2, accuracy: 0.0001)
        XCTAssertEqual(plan.to, 2.84, accuracy: 0.0001)
        XCTAssertEqual(audio.cuts(at: plan.cutTimes).map(\.startSeconds), plan.cutTimes, "a cut falls exactly where the plan says")
        XCTAssertEqual(audio.pages(from: plan.cutStart, to: plan.cutEnd), (30..<71).map(id))
        XCTAssertTrue(plan.isTrue(of: shown, audio: audio.stretch))
    }

    func testACutIsLookedAtBeforeItIsStored() async throws {
        try usePagesOfEqualLength()
        for n in 0..<6 { try send(n, at: Double(n)) }
        let shown = try await sync()
        let found = try await context().pipeline().shownAudio(of: shown)
        let audio = try XCTUnwrap(found[0])
        let cuts = audio.cuts(at: [0.09, 0.17])
        XCTAssertEqual(cuts.count, 2)
        var boundaries = ConversationBoundaries(fileURL: boundariesURL)
        var works = try await context().wouldCut(audio, at: cuts)
        XCTAssertTrue(works)
        XCTAssertEqual(boundaries.splitBefore, [], "looking changes nothing")
        try send(20, at: 2.5)
        works = try await context().wouldCut(audio, at: cuts)
        XCTAssertFalse(works, "a late page would be in the middle piece")
        let before = boundaries
        try boundaries.split(at: cuts.map(\.pageKey))
        XCTAssertNotEqual(boundaries, before)
        try boundaries.restore(before)
        XCTAssertEqual(boundaries, before)
    }

    func testAStretchInsideOnePageIsNoPiece() async throws {
        try usePagesOfEqualLength()
        for n in 0..<4 { try send(n, at: Double(n)) }
        let shown = try await sync()
        let found = try await context().pipeline().shownAudio(of: shown)
        let audio = try XCTUnwrap(found[0])
        XCTAssertNil(audio.pages(from: 0.05, to: 0.06))
        XCTAssertNil(audio.pages(from: 0.01, to: 0.09), "a cut in the first page is no cut")
        XCTAssertEqual(audio.pages(from: nil, to: 0.09), [id(0), id(1)])
        XCTAssertEqual(audio.pages(from: 0.09, to: nil), [id(2), id(3)])
        XCTAssertEqual(audio.pages(from: nil, to: nil), (0..<4).map(id))
    }

    func testAMergeTakesExactlyWhatTheRecordingsShowed() async throws {
        try usePagesOfEqualLength()
        for n in 0..<2 { try send(n, at: Double(n)) }
        try send(2, at: 600, silent: true)
        for n in 3..<5 { try send(n, at: 600 + Double(n)) }
        for n in 5..<7 { try send(n, at: 1_200 + Double(n)) }
        let three = try await sync()
        let plan = try await context().joinPlan(for: three)
        XCTAssertEqual(plan?.pageKeys, [id(2).stableKey, id(5).stableKey])
        XCTAssertEqual(try XCTUnwrap(plan).offsets[0], 0.08, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(plan).offsets[1], 0.16, accuracy: 0.0001)
        var none = try await context().joinPlan(for: [three[0], three[2]])
        XCTAssertNil(none, "the one in between is not chosen")
        try send(20, at: 600.5)
        none = try await context().joinPlan(for: three)
        XCTAssertNil(none, "a late page that was not imported")
        _ = try ledger.remove([id(20)])
        gap = 900_000
        none = try await context().joinPlan(for: Array(three[1...]))
        XCTAssertNil(none, "with the longer gap they are part of the first one")
    }
}
