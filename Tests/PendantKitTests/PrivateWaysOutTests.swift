import Domain
import Foundation
import XCTest
@testable import PendantKit

/// The mark through the changes of the iPhone, and in export v1.
final class PrivateWaysOutTests: XCTestCase {
    private var root: URL!
    private var store: LocalLibraryStore!
    private var recording: LibraryRecording!

    override func setUp() async throws {
        root = try PageFixtures.makeRoot("Private")
        store = try LocalLibraryStore(rootURL: root)
        recording = LibraryRecording(title: "One", source: .pendant(deviceName: "Pendant"), tags: ["a"])
        try await store.create(recording)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private func seen() throws -> LibraryRecording {
        try XCTUnwrap(PhoneSnapshot.make(root: root, imported: ImportedPages(), known: nil)?.recordings.first { $0.id == recording.id })
    }

    private func send(_ edit: PhoneEdit, seen: Date?, log: PhoneChangeLog) async throws -> ChangeAnswer {
        let change = PhoneChange(recordingID: recording.id, seenUpdatedAt: seen, edit: edit)
        let answers = try await log.apply([change]) { _ in .failed("not asked") }
        return answers[0]
    }

    func testAnOldRemovalDoesNotRemoveANewerMark() async throws {
        let log = PhoneChangeLog(store: store, libraryFolder: root)
        try await store.update(id: recording.id) { $0.setPrivate(true) }
        let old = try seen()
        try await store.update(id: recording.id) { $0.setPrivate(false) }
        try await store.update(id: recording.id) { $0.setPrivate(true) }
        for date in [old.updatedAt, nil] {
            let answer = try await send(.privateMark(false, on: old), seen: date, log: log)
            XCTAssertEqual(answer.result, .merged, "the iPhone shows a message only with this result")
            XCTAssertTrue(try XCTUnwrap(answer.message).contains("stays Private"))
            XCTAssertTrue(try seen().isPrivate)
        }
        let present = try seen()
        let answer = try await send(.privateMark(false, on: present), seen: present.updatedAt, log: log)
        XCTAssertEqual(answer.result, .applied)
        XCTAssertNil(answer.message)
        XCTAssertFalse(try seen().isPrivate)
    }

    func testOnAndOffBeforeTheIPhoneGotTheLibraryAgain() async throws {
        let log = PhoneChangeLog(store: store, libraryFolder: root), before = try seen()
        let on = try await send(.privateMark(true, on: before), seen: before.updatedAt, log: log)
        XCTAssertEqual(on.result, .applied)
        let off = try await send(.tags(added: [], removed: ["Private"]), seen: before.updatedAt, log: log)
        XCTAssertEqual(off.result, .applied)
        XCTAssertEqual(try seen().tags, ["a"])
    }

    /// The iPhone app of today knows only tags.
    func testAnOldIPhoneAppSetsAndRemovesTheTag() async throws {
        let log = PhoneChangeLog(store: store, libraryFolder: root)
        _ = try await send(.tags(added: ["private"], removed: []), seen: try seen().updatedAt, log: log)
        XCTAssertTrue(try seen().isPrivate)
        _ = try await send(.tags(added: [], removed: ["private"]), seen: try seen().updatedAt, log: log)
        XCTAssertFalse(try seen().isPrivate)
    }

    func testExportV1LeavesOutPrivateAndItsMerges() {
        let now = Date(timeIntervalSince1970: 1_797_757_200)
        func made(_ title: String) -> LibraryRecording {
            LibraryRecording(title: title, source: .pendant(deviceName: "P"), startedAt: now.addingTimeInterval(-9_000), createdAt: now.addingTimeInterval(-9_000),
                             processingState: .ready, transcriptSegments: [TranscriptSegment(startTime: 0, endTime: 1, text: title)])
        }
        var secret = made("secret"), open = made("open")
        let gone = MergedRecordings.Entry(id: UUID(), into: secret.id, at: now), other = MergedRecordings.Entry(id: UUID(), into: open.id, at: now)
        func export() -> LibraryExport { LibraryExport.make(recordings: [secret, open], owner: OwnerProfile(), merged: [gone, other], now: now) }
        XCTAssertEqual(export().recordings.count, 2)
        secret.setPrivate(true)
        XCTAssertEqual(export().recordings.map(\.title), ["open"])
        XCTAssertEqual(export().merged, [.init(id: other.id, into: open.id)])
        open.tags = ["PRIVATE"]
        XCTAssertEqual(export().recordings, [])
    }

    /// The bytes of a library without the mark, as they were before the mark existed.
    func testExportV1IsTheSameWithoutTheMark() throws {
        let now = Date(timeIntervalSince1970: 1_797_757_200), id = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let one = LibraryRecording(id: id, title: "Garden", source: .pendant(deviceName: "P"), startedAt: now.addingTimeInterval(-9_000), createdAt: now.addingTimeInterval(-9_000),
                                   processingState: .ready, tags: ["a"], transcriptSegments: [TranscriptSegment(startTime: 0, endTime: 2, text: "Hello.")])
        let text = String(decoding: try LibraryExport.make(recordings: [one], owner: OwnerProfile(), merged: [], now: now).json(), as: UTF8.self)
        XCTAssertEqual(text, """
        {
          "exportedAt" : "2026-12-20T09:00:00Z",
          "merged" : [

          ],
          "recordings" : [
            {
              "endedAt" : "2026-12-20T06:30:02Z",
              "id" : "00000000-0000-0000-0000-000000000001",
              "lines" : [
                {
                  "end" : "2026-12-20T06:30:02Z",
                  "isOwner" : false,
                  "speaker" : null,
                  "speakerGuessed" : false,
                  "start" : "2026-12-20T06:30:00Z",
                  "text" : "Hello."
                }
              ],
              "startedAt" : "2026-12-20T06:30:00Z",
              "title" : "Garden"
            }
          ],
          "version" : 1
        }

        """)
    }
}
