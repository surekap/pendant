import Domain
import XCTest
@testable import PendantKit

final class LibraryExportTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_797_757_200) // 2026-12-20T09:00:00Z
    private var now: Date { base }
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("library-export-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func line(_ start: TimeInterval, _ end: TimeInterval, _ text: String = "Hello.", speaker: String? = nil) -> TranscriptSegment {
        TranscriptSegment(startTime: start, endTime: end, text: text, speaker: speaker)
    }

    /// A settled, ready Pendant recording with one line, unless changed.
    private func recording(
        id: UUID = UUID(), started: TimeInterval = -3600, changedAgo: TimeInterval? = 1800,
        state: LibraryProcessingState = .ready, source: RecordingSource = .pendant(deviceName: "P"),
        segments: [TranscriptSegment]? = nil, ended: TimeInterval? = nil
    ) -> LibraryRecording {
        var result = LibraryRecording(
            id: id, title: "Pendant recording", source: source,
            startedAt: now.addingTimeInterval(started),
            endedAt: ended.map { now.addingTimeInterval($0) },
            createdAt: now.addingTimeInterval(-86_400),
            processingState: state,
            transcriptSegments: segments ?? [line(1, 4)]
        )
        result.audioChangedAt = changedAgo.map { now.addingTimeInterval(-$0) }
        return result
    }

    private func make(_ recordings: [LibraryRecording], owner: OwnerProfile = OwnerProfile(),
                      merged: [MergedRecordings.Entry] = []) -> LibraryExport {
        LibraryExport.make(recordings: recordings, owner: owner, merged: merged, now: now)
    }

    // MARK: who is exported

    func testASettledReadyRecordingIsExportedAtThirtyMinutesButNotBefore() {
        XCTAssertEqual(LibraryExport.settleTime, 1800)
        XCTAssertEqual(make([recording(changedAgo: 1800)]).recordings.count, 1)
        XCTAssertEqual(make([recording(changedAgo: 1799)]).recordings.count, 0)
    }

    func testWithoutAudioChangedAtTheCreationTimeCounts() {
        var old = recording(changedAgo: nil)
        old.createdAt = now.addingTimeInterval(-1800)
        XCTAssertEqual(make([old]).recordings.count, 1)
        old.createdAt = now.addingTimeInterval(-1799)
        XCTAssertEqual(make([old]).recordings.count, 0)
    }

    func testATimeInTheFutureIsNotSettled() {
        XCTAssertEqual(make([recording(changedAgo: -10)]).recordings.count, 0)
        var old = recording(changedAgo: nil)
        old.createdAt = now.addingTimeInterval(10)
        XCTAssertEqual(make([old]).recordings.count, 0)
    }

    func testOnlyReadyPendantRecordingsWithVisibleTextAreExported() {
        let hidden = line(1, 2, "Hidden")
        var allHidden = recording(segments: [hidden])
        allHidden.hiddenSegmentIDs = [hidden.id]
        let ready = recording()
        let list = [
            ready,
            recording(state: .captured), recording(state: .processing), recording(state: .failed), recording(state: .queued),
            recording(source: .macApplication(name: "Zoom")), recording(source: .systemAudio), recording(source: .imported),
            recording(segments: []), recording(segments: [line(1, 2, "   \n ")]), allHidden
        ]
        XCTAssertEqual(make(list).recordings.map(\.id), [ready.id])
    }

    func testRecordingsAreSortedByStartThenIDAndLinesByOffset() {
        let low = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let high = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        let late = recording(id: UUID(), started: -100)
        let first = recording(id: high, started: -500)
        let second = recording(id: low, started: -500)
        let result = make([late, first, second])
        XCTAssertEqual(result.recordings.map(\.id), [low, high, late.id])
        let lines = make([recording(segments: [line(9, 10, "c"), line(1, 2, "a"), line(5, 6, "b")])]).recordings[0].lines
        XCTAssertEqual(lines.map(\.text), ["a", "b", "c"])
        XCTAssertEqual(make([late, first, second]), make([second, late, first]))
    }

    // MARK: lines

    func testLineTimesFollowTheClockAnchorsAndTheEndIsStartPlusLength() {
        var r = recording(segments: [line(12, 14), line(8, 10, "before")])
        r.clockAnchors = [
            ClockAnchor(audioOffset: 0, wallTime: now.addingTimeInterval(-3600)),
            ClockAnchor(audioOffset: 10, wallTime: now.addingTimeInterval(-3600 + 300))
        ]
        let lines = make([r]).recordings[0].lines
        // The line at 8 s ends exactly at the next anchor; its end must not jump over the silence.
        XCTAssertEqual(lines[0].start, now.addingTimeInterval(-3600 + 8))
        XCTAssertEqual(lines[0].end, now.addingTimeInterval(-3600 + 10))
        XCTAssertEqual(lines[1].start, now.addingTimeInterval(-3600 + 302))
        XCTAssertEqual(lines[1].end, now.addingTimeInterval(-3600 + 304))
    }

    func testWithoutAnchorsTheLineStartsAtStartedAtPlusOffset() {
        let r = recording(started: -3600, segments: [line(5, 7)])
        XCTAssertEqual(make([r]).recordings[0].lines[0].start, now.addingTimeInterval(-3600 + 5))
    }

    func testHiddenLinesAndEmptyLinesAreLeftOut() {
        let hidden = line(1, 2, "Hidden")
        var r = recording(segments: [hidden, line(3, 4, "Shown"), line(5, 6, "  ")])
        r.hiddenSegmentIDs = [hidden.id]
        XCTAssertEqual(make([r]).recordings[0].lines.map(\.text), ["Shown"])
    }

    func testSpeakerIsTheNameOrNullAndOwnerFollowsTheName() {
        var r = recording(segments: [
            line(1, 2, "a", speaker: "Speaker 1"), line(3, 4, "b", speaker: "Speaker 2"),
            line(5, 6, "c", speaker: "Speaker 3"), line(7, 8, "d", speaker: nil), line(9, 10, "e", speaker: "Speaker 4")
        ])
        r.speakerNames = ["Speaker 2": "  Anna ", "Speaker 3": "   ", "Speaker 4": "Robin"]
        r.guessedSpeakerLabels = ["Speaker 4"] // a guessed name still counts
        let lines = make([r], owner: OwnerProfile(name: "Robin")).recordings[0].lines
        XCTAssertEqual(lines.map(\.speaker), [nil, "Anna", nil, nil, "Robin"])
        XCTAssertEqual(lines.map(\.isOwner), [false, false, false, false, true])
    }

    func testAMergeNeverGivesTheWordsOfOnePersonToAnother() {
        let mine = MarkedTranscript(lines: [line(0, 1, "mine", speaker: "Speaker 1"), line(1, 2, "theirs", speaker: "Speaker 2")], names: ["Speaker 1": "Alex"])
        let other = MarkedTranscript(lines: [line(0, 1, "a stranger", speaker: "Speaker 1"), line(1, 2, "mine too", speaker: "Speaker 2"), line(2, 3, "a friend", speaker: "Speaker 3")],
                                     names: ["Speaker 2": "Alex", "Speaker 3": "Robin"])
        for parts in [[mine, other], [other, mine], [other, mine, other]] {
            var merged = recording(segments: [])
            merged.marked = .joined(parts.enumerated().map { ($0.element, Double($0.offset) * 10) })
            let lines = make([merged], owner: OwnerProfile(name: "Alex")).recordings[0].lines
            XCTAssertEqual(Set(lines.filter(\.isOwner).map(\.text)), ["mine", "mine too"])
            XCTAssertEqual(Set(lines.filter { !$0.isOwner }.map(\.text)), ["theirs", "a stranger", "a friend"])
        }
    }

    func testNobodyIsTheOwnerWhenNoOneIsMarked() {
        var r = recording(segments: [line(1, 2, "a", speaker: "Speaker 1")])
        r.speakerNames = ["Speaker 1": "Robin"]
        XCTAssertEqual(make([r]).recordings[0].lines.map(\.isOwner), [false])
    }

    func testEndedAtFallsBackToTheEndOfTheLastLine() {
        let without = recording(started: -3600, segments: [line(1, 4), line(10, 12)])
        XCTAssertEqual(make([without]).recordings[0].endedAt, now.addingTimeInterval(-3600 + 12))
        let with = recording(started: -3600, segments: [line(1, 4)], ended: -3000)
        XCTAssertEqual(make([with]).recordings[0].endedAt, now.addingTimeInterval(-3000))
    }

    // MARK: merged

    private func entry(_ id: UUID, _ into: UUID) -> MergedRecordings.Entry { .init(id: id, into: into, at: now) }

    func testMergedKeepsOnlyGoneRecordingsThatPointIntoThisExport() {
        let target = recording()
        let unsettled = recording(changedAgo: 5)
        let gone = UUID(), elsewhere = UUID()
        let result = make([target, unsettled], merged: [
            entry(gone, target.id),
            entry(target.id, elsewhere), // still in the library: not gone
            entry(UUID(), unsettled.id), // its target is in the library but not in this export
            entry(UUID(), UUID()) // its target is unknown
        ])
        XCTAssertEqual(result.merged, [.init(id: gone, into: target.id)])
    }

    func testTheLastEntryForOneIDWins() {
        let target = recording(), gone = UUID()
        XCTAssertEqual(make([target], merged: [entry(gone, UUID()), entry(gone, target.id)]).merged, [.init(id: gone, into: target.id)])
        XCTAssertEqual(make([target], merged: [entry(gone, target.id), entry(gone, UUID())]).merged, [])
    }

    func testAChainOfMergesPointsEveryoneAtTheFinalRecording() {
        let c = recording()
        let a = UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!
        let b = UUID(uuidString: "00000000-0000-0000-0000-00000000000B")!
        let result = make([c], merged: [entry(b, c.id), entry(a, b)])
        XCTAssertEqual(result.merged, [.init(id: a, into: c.id), .init(id: b, into: c.id)])
    }

    func testAChainThatEndsOutsideTheExportOrInALoopIsLeftOut() {
        let c = recording(changedAgo: 5) // not settled: not in the export
        let d = recording()
        let a = UUID(), b = UUID(), x = UUID(), y = UUID()
        let result = make([c, d], merged: [entry(a, b), entry(b, c.id), entry(x, y), entry(y, x), entry(UUID(), d.id)])
        XCTAssertEqual(result.merged.map(\.into), [d.id])
    }

    func testAMergeIntoItselfIsLeftOut() {
        let d = recording(), a = UUID()
        XCTAssertEqual(make([d], merged: [entry(a, a)]).merged, [])
    }

    // MARK: JSON

    func testTheJSONHasExactlyTheAgreedKeysAndTimesInUTC() throws {
        let id = UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964FF")!
        let gone = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        var r = recording(id: id, started: -3600, segments: [line(1, 4, "Hello.", speaker: "Speaker 1"), line(5, 6, "Bye.")], ended: -3000)
        r.speakerNames = ["Speaker 1": "Anna"]
        let data = try make([r], merged: [entry(gone, id)]).json()
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["version", "exportedAt", "recordings", "merged"])
        XCTAssertEqual(object["version"] as? Int, 1)
        XCTAssertEqual(object["exportedAt"] as? String, "2026-12-20T09:00:00Z")
        let rec = try XCTUnwrap((object["recordings"] as? [[String: Any]])?.first)
        XCTAssertEqual(Set(rec.keys), ["id", "title", "startedAt", "endedAt", "lines"])
        XCTAssertEqual(rec["id"] as? String, "6F9619FF-8B86-D011-B42D-00C04FC964FF")
        XCTAssertEqual(rec["title"] as? String, "Pendant recording")
        XCTAssertEqual(rec["startedAt"] as? String, "2026-12-20T08:00:00Z")
        XCTAssertEqual(rec["endedAt"] as? String, "2026-12-20T08:10:00Z")
        let lines = try XCTUnwrap(rec["lines"] as? [[String: Any]])
        XCTAssertEqual(Set(lines[0].keys), ["start", "end", "text", "speaker", "speakerGuessed", "isOwner"])
        XCTAssertEqual(lines[0]["start"] as? String, "2026-12-20T08:00:01Z")
        XCTAssertEqual(lines[0]["end"] as? String, "2026-12-20T08:00:04Z")
        XCTAssertEqual(lines[0]["speaker"] as? String, "Anna")
        XCTAssertEqual(lines[0]["isOwner"] as? Bool, false)
        XCTAssertTrue(lines[1].keys.contains("speaker"), "a missing name is written as null")
        XCTAssertTrue(lines[1]["speaker"] is NSNull)
        let merged = try XCTUnwrap((object["merged"] as? [[String: Any]])?.first)
        XCTAssertEqual(Set(merged.keys), ["id", "into"])
        XCTAssertEqual(merged["id"] as? String, gone.uuidString)
    }

    func testAGuessIsMarkedAndTheOwnerRuleStaysTheSame() throws {
        var r = recording(started: -3600, segments: [line(1, 2, "a", speaker: "Speaker 1"), line(3, 4, "b", speaker: "Speaker 2")], ended: -3000)
        r.speakerNames = ["Speaker 1": "Anna", "Speaker 2": "Anna"]
        r.guessedSpeakerLabels = ["Speaker 2"]
        let lines = try XCTUnwrap(LibraryExport.make(recordings: [r], owner: OwnerProfile(name: "Anna"), merged: [], now: now).recordings.first).lines
        XCTAssertEqual(lines.map(\.speakerGuessed), [false, true])
        XCTAssertEqual(lines.map(\.isOwner), [true, true])
    }

    func testTheSameLibraryGivesTheSameBytes() throws {
        let list = [recording(started: -100), recording(started: -200)]
        XCTAssertEqual(try make(list).json(), try make(list.reversed()).json())
    }

    // MARK: audioChangedAt

    func testAudioChangedAtSurvivesSavingAndAnOldFileWithoutItStillDecodes() throws {
        let r = recording()
        let back = try JSONDecoder().decode(LibraryRecording.self, from: JSONEncoder().encode(r))
        XCTAssertEqual(back.audioChangedAt, r.audioChangedAt)
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(r)) as! [String: Any]
        json.removeValue(forKey: "audioChangedAt")
        let old = try JSONDecoder().decode(LibraryRecording.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(old.audioChangedAt)
    }

    // MARK: merged-recordings.json

    func testMergedRecordingsStartsEmptyAndKeepsWhatWasAdded() throws {
        let merged = MergedRecordings(root: root)
        XCTAssertEqual(try merged.entries, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("merged-recordings.json").path))
        let a = UUID(), b = UUID(), c = UUID()
        try merged.add(a, into: b)
        try merged.add(b, into: c)
        XCTAssertEqual(try MergedRecordings(root: root).entries.map { [$0.id, $0.into] }, [[a, b], [b, c]])
        try merged.add(a, into: c) // the same id again: replaced, not repeated
        XCTAssertEqual(try merged.entries.map { [$0.id, $0.into] }, [[b, c], [a, c]])
    }

    func testAnUnreadableFileIsNeverReplacedByAddAndEntriesThrow() throws {
        let file = root.appendingPathComponent("merged-recordings.json")
        for bad in ["not json {", "", "[1,2]", "{\"entries\": 5}"] {
            try Data(bad.utf8).write(to: file)
            let merged = MergedRecordings(root: root)
            XCTAssertThrowsError(try merged.entries, bad)
            XCTAssertThrowsError(try merged.add(UUID(), into: UUID()), bad)
            XCTAssertEqual(try Data(contentsOf: file), Data(bad.utf8), "the old file must stay as it was")
        }
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true) // a directory in its place
        XCTAssertThrowsError(try MergedRecordings(root: root).entries)
        XCTAssertThrowsError(try MergedRecordings(root: root).add(UUID(), into: UUID()))
    }

    // MARK: reading the library without changing it

    private func listing(_ folder: URL) throws -> [String] {
        let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey])!
        return try walker.compactMap { item -> String? in
            let url = item as! URL
            let values = try url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            return "\(url.path)|\(values.fileSize ?? -1)|\(values.contentModificationDate?.timeIntervalSince1970 ?? 0)"
        }.sorted()
    }

    func testReadingALibraryChangesNothingOnDisk() async throws {
        let store = try LocalLibraryStore(rootURL: root)
        let ready = recording()
        try await store.create(ready)
        try await store.create(recording(state: .captured))
        try OwnerProfile(name: "Robin").save(root: root)
        let gone = UUID()
        try MergedRecordings(root: root).add(gone, into: ready.id)
        let before = try listing(root)
        let export = try LibraryExport.read(root: root, now: now)
        XCTAssertEqual(try listing(root), before)
        XCTAssertEqual(export.recordings.map(\.id), [ready.id])
        XCTAssertEqual(export.merged, [.init(id: gone, into: ready.id)])
    }

    func testAFolderWithoutALibraryFileGivesEmptyListsAndStaysEmpty() throws {
        let export = try LibraryExport.read(root: root, now: now)
        XCTAssertEqual(export.recordings, [])
        XCTAssertEqual(export.merged, [])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }

    func testAMissingFolderIsAnErrorAndIsNotCreated() {
        let missing = root.appendingPathComponent("nope")
        XCTAssertThrowsError(try LibraryExport.read(root: missing, now: now))
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
    }

    func testADamagedMergeFileOrLibraryFileFailsTheRead() throws {
        try Data("garbage".utf8).write(to: root.appendingPathComponent("merged-recordings.json"))
        XCTAssertThrowsError(try LibraryExport.read(root: root, now: now))
        try FileManager.default.removeItem(at: root.appendingPathComponent("merged-recordings.json"))
        try Data("garbage".utf8).write(to: root.appendingPathComponent("library.json"))
        XCTAssertThrowsError(try LibraryExport.read(root: root, now: now))
    }

    // MARK: export-done

    func testTheReceiptIsWrittenAndReadBackWithAndWithoutFractions() throws {
        for (text, seconds) in [("2026-12-20T09:15:00Z", 1_797_758_100.0), ("2026-12-20T09:15:00.250Z", 1_797_758_100.25)] {
            let date = try XCTUnwrap(ExportReceipt.date(from: text))
            XCTAssertEqual(date.timeIntervalSince1970, seconds, accuracy: 0.0005)
            try ExportReceipt(importedAt: date).write(in: root)
            XCTAssertEqual(ExportReceipt.read(in: root)?.importedAt.timeIntervalSince1970 ?? 0, seconds, accuracy: 0.0005)
        }
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("secondbrain.json"))) as? [String: Any]
        XCTAssertEqual(object.map { Set($0.keys) }, ["importedAt"])
        XCTAssertEqual(object?["importedAt"] as? String, "2026-12-20T09:15:00.250Z")
        try ExportReceipt(importedAt: Date(timeIntervalSince1970: 1_797_758_100)).write(in: root)
        let plain = try JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("secondbrain.json"))) as? [String: Any]
        XCTAssertEqual(plain?["importedAt"] as? String, "2026-12-20T09:15:00Z")
    }

    func testOtherTimeTextsAreNotDates() {
        for bad in ["", "yesterday", "2026-12-20", "2026-12-20 09:15:00", "1797758100", "2026-12-20T09:15:00"] {
            XCTAssertNil(ExportReceipt.date(from: bad), bad)
        }
    }
}
