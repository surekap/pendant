import Domain
import XCTest
@testable import PendantKit

final class MergeFinishTests: XCTestCase {
    private var root: URL!
    private var store: LocalLibraryStore!
    private let now = Date(timeIntervalSince1970: 1_797_757_200)

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("merge-finish-\(UUID().uuidString)")
        store = try LocalLibraryStore(rootURL: root)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private func ready(_ text: String, media: String? = nil, started: TimeInterval = -3600) -> LibraryRecording {
        var r = LibraryRecording(
            title: text, source: .pendant(deviceName: "P"), mediaRelativePath: media,
            startedAt: now.addingTimeInterval(started), createdAt: now.addingTimeInterval(-86_400), processingState: .ready,
            transcriptSegments: [TranscriptSegment(startTime: 1, endTime: 2, text: text)])
        r.audioChangedAt = now.addingTimeInterval(-7200)
        return r
    }

    private func exportNow() throws -> LibraryExport { try LibraryExport.read(root: root, now: now) }

    func testASuccessfulMergeWritesEveryEntryAndDeletesTheOthers() async throws {
        let first = ready("joined"), a = ready("a", started: -3000), b = ready("b", started: -2000)
        for r in [first, a, b] { try await store.create(r) }
        let failed = try await MergedRecordings(root: root).finishMerge([a.id, b.id], into: first.id, store: store)
        XCTAssertEqual(failed, [])
        let export = try exportNow()
        XCTAssertEqual(export.recordings.map(\.id), [first.id])
        XCTAssertEqual(Set(export.merged.map(\.id)), [a.id, b.id])
        XCTAssertEqual(Set(export.merged.map(\.into)), [first.id])
    }

    func testWhenTheEntriesCannotBeWrittenNothingIsDeleted() async throws {
        let first = ready("joined"), a = ready("a"), b = ready("b")
        for r in [first, a, b] { try await store.create(r) }
        let file = root.appendingPathComponent("merged-recordings.json")
        try Data("garbage".utf8).write(to: file)
        do {
            _ = try await MergedRecordings(root: root).finishMerge([a.id, b.id], into: first.id, store: store)
            XCTFail("should throw")
        } catch {}
        let left = await store.recordings().map(\.id)
        XCTAssertEqual(Set(left), [first.id, a.id, b.id])
        XCTAssertEqual(try Data(contentsOf: file), Data("garbage".utf8))
    }

    func testADeleteThatFailsKeepsItsEntryDeletesTheOthersAndExportsTheTextOnce() async throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent("m"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: root.appendingPathComponent("m/audio.wav"))
        try Data("not a folder".utf8).write(to: root.appendingPathComponent(".trash")) // a delete that moves this audio cannot work
        let first = ready("joined"), stuck = ready("stuck", media: "m/audio.wav", started: -3000), b = ready("b", started: -2000)
        for r in [first, stuck, b] { try await store.create(r) }
        let failed = try await MergedRecordings(root: root).finishMerge([stuck.id, b.id], into: first.id, store: store)
        XCTAssertEqual(failed, [stuck.id])
        let left = await store.recordings().map(\.id)
        XCTAssertEqual(Set(left), [first.id, stuck.id])
        let export = try exportNow()
        XCTAssertEqual(export.recordings.map(\.id), [first.id], "the stuck recording's text is already in the first one")
        XCTAssertEqual(Set(export.merged.map(\.id)), [stuck.id, b.id])
    }

    func testAMergedAwayRecordingIsHeldBackWhileItsTargetIsNotExportedYet() throws {
        var target = ready("t")
        target.audioChangedAt = now.addingTimeInterval(-10)
        let k = ready("k")
        let result = LibraryExport.make(recordings: [target, k], owner: OwnerProfile(), merged: [.init(id: k.id, into: target.id)], now: now)
        XCTAssertEqual(result.recordings, [])
        let later = LibraryExport.make(recordings: [target, k], owner: OwnerProfile(), merged: [.init(id: k.id, into: target.id)], now: now.addingTimeInterval(3600))
        XCTAssertEqual(later.recordings.map(\.id), [target.id])
        XCTAssertEqual(later.merged, [.init(id: k.id, into: target.id)])
    }

    func testAnEntryWhoseTargetIsNotInTheLibraryOrIsALoopHasNoEffect() {
        let k = ready("k"), other = ready("o", started: -100)
        let gone = UUID()
        let stale = LibraryExport.make(recordings: [k], owner: OwnerProfile(), merged: [.init(id: k.id, into: gone)], now: now)
        XCTAssertEqual(stale.recordings.map(\.id), [k.id])
        XCTAssertEqual(stale.merged, [])
        let loop = LibraryExport.make(recordings: [k, other], owner: OwnerProfile(),
                                      merged: [.init(id: k.id, into: other.id), .init(id: other.id, into: k.id)], now: now)
        XCTAssertEqual(loop.recordings.count, 2, "no text may disappear because of a loop")
        XCTAssertEqual(loop.merged, [])
    }

    func testAChainThroughAKeptRecordingEndsAtTheLastOne() {
        let a = ready("a", started: -300), b = ready("b", started: -200), c = ready("c", started: -100)
        let result = LibraryExport.make(recordings: [a, b, c], owner: OwnerProfile(),
                                        merged: [.init(id: a.id, into: b.id), .init(id: b.id, into: c.id)], now: now)
        XCTAssertEqual(result.recordings.map(\.id), [c.id])
        XCTAssertEqual(result.merged, [.init(id: a.id, into: c.id), .init(id: b.id, into: c.id)].sorted { $0.id.uuidString < $1.id.uuidString })
    }

    func testPreflightFailsOnAnUnreadableFileOrAFolderThatCannotBeWritten() throws {
        XCTAssertNoThrow(try MergedRecordings(root: root).preflight())
        let file = root.appendingPathComponent("merged-recordings.json")
        try Data("garbage".utf8).write(to: file)
        XCTAssertThrowsError(try MergedRecordings(root: root).preflight()) { XCTAssertTrue("\($0.localizedDescription)".contains("merged-recordings.json")) }
        try FileManager.default.removeItem(at: file)
        try FileManager.default.removeItem(at: root.appendingPathComponent("merged-recordings.lock"))
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: root.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path) }
        XCTAssertThrowsError(try MergedRecordings(root: root).preflight())
    }

    func testMarkingTheAudioChangedTakesTheRecordingOutOfTheExportAtOnce() throws {
        var r = ready("a")
        XCTAssertEqual(LibraryExport.make(recordings: [r], owner: OwnerProfile(), merged: [], now: now).recordings.count, 1)
        r.markAudioChanged(at: now)
        XCTAssertEqual(r.processingState, .captured)
        XCTAssertEqual(r.audioChangedAt, now)
        XCTAssertEqual(LibraryExport.make(recordings: [r], owner: OwnerProfile(), merged: [], now: now).recordings.count, 0)
        r.processingState = .ready // transcribed again, but only just changed
        XCTAssertEqual(LibraryExport.make(recordings: [r], owner: OwnerProfile(), merged: [], now: now.addingTimeInterval(1799)).recordings.count, 0)
    }

    func testAudioChangedAtSurvivesASaveAndAReloadThroughTheStore() async throws {
        var r = ready("a")
        r.audioChangedAt = Date(timeIntervalSince1970: 1_797_000_123)
        try await store.create(r)
        let reopened = try LocalLibraryStore(rootURL: root)
        let back = await reopened.recording(id: r.id)
        XCTAssertEqual(back?.audioChangedAt, r.audioChangedAt)
    }

    func testTheWholeJSONMatchesOneFixedText() throws {
        let id = UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964FF")!
        let gone = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        var r = LibraryRecording(id: id, title: "Pendant recording", source: .pendant(deviceName: "P"),
            startedAt: now.addingTimeInterval(-3600), endedAt: now.addingTimeInterval(-3000), createdAt: now.addingTimeInterval(-86_400),
            processingState: .ready,
            transcriptSegments: [TranscriptSegment(startTime: 1, endTime: 4, text: "Hello.", speaker: "Speaker 1"),
                                 TranscriptSegment(startTime: 5, endTime: 6, text: "Bye.")],
            speakerNames: ["Speaker 1": "Anna"])
        r.audioChangedAt = now.addingTimeInterval(-7200)
        let json = try LibraryExport.make(recordings: [r], owner: OwnerProfile(), merged: [.init(id: gone, into: id)], now: now).json()
        let expected = """
        {
          "exportedAt" : "2026-12-20T09:00:00Z",
          "merged" : [
            {
              "id" : "11111111-2222-3333-4444-555555555555",
              "into" : "6F9619FF-8B86-D011-B42D-00C04FC964FF"
            }
          ],
          "recordings" : [
            {
              "endedAt" : "2026-12-20T08:10:00Z",
              "id" : "6F9619FF-8B86-D011-B42D-00C04FC964FF",
              "lines" : [
                {
                  "end" : "2026-12-20T08:00:04Z",
                  "isOwner" : false,
                  "speaker" : "Anna",
                  "start" : "2026-12-20T08:00:01Z",
                  "text" : "Hello."
                },
                {
                  "end" : "2026-12-20T08:00:06Z",
                  "isOwner" : false,
                  "speaker" : null,
                  "start" : "2026-12-20T08:00:05Z",
                  "text" : "Bye."
                }
              ],
              "startedAt" : "2026-12-20T08:00:00Z",
              "title" : "Pendant recording"
            }
          ],
          "version" : 1
        }

        """
        XCTAssertEqual(String(decoding: json, as: UTF8.self), expected)
    }
}
