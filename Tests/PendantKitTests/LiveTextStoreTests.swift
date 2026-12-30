import Domain
import Foundation
import XCTest
@testable import PendantKit

final class LiveTextStoreTests: XCTestCase {
    private let begin = Date(timeIntervalSince1970: 1_800_000_000)
    private var root: URL!
    private var store: LiveTextStore!
    private func at(_ seconds: Double) -> Date { begin.addingTimeInterval(seconds) }

    override func setUpWithError() throws {
        root = try PageFixtures.makeRoot("LiveText")
        store = LiveTextStore(libraryFolder: root)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func line(_ start: Double, _ end: Double, _ text: String = "secret-live-words") -> LiveLine { LiveLine(start: at(start), end: at(end), text: text) }

    private func save(ended: Bool = true, _ lines: LiveLine...) throws -> LiveSession {
        let session = LiveSession(id: UUID(), start: begin, end: ended ? at(1_000) : nil, lines: lines)
        try store.save(session)
        return session
    }

    private func recording(_ start: Double, _ end: Double, text: Bool = true, state: LibraryProcessingState = .ready) -> LibraryRecording {
        LibraryRecording(title: "Talk", source: .pendant(deviceName: "Pendant"), startedAt: at(start), endedAt: at(end), processingState: state,
                         transcriptSegments: text ? [TranscriptSegment(startTime: 0, endTime: 1, text: "final")] : [])
    }

    func testASessionComesBack() throws {
        let one = try save(line(0, 5))
        XCTAssertEqual(store.sessions(), [one])
        let mode = try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent("Live/\(one.id.uuidString).json").path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        try store.delete(one.id)
        XCTAssertEqual(store.sessions(), [])
        XCTAssertNoThrow(try store.delete(one.id), "gone is gone")
    }

    func testFinishedRecordingsThatCoverEachLineReplaceIt() throws {
        let one = try save(line(10, 20), line(500, 510)), first = recording(8, 30), second = recording(490, 508), other = recording(2_000, 2_100)
        XCTAssertEqual(try store.clean(recordings: [first, second, other], now: at(1_100)), [one.id: [first.id, second.id]], "the page times are a few seconds rough")
        XCTAssertEqual(store.sessions(), [])
    }

    func testARecordingWithoutATranscriptDoesNot() throws {
        let one = try save(line(10, 20))
        XCTAssertEqual(try store.clean(recordings: [recording(0, 100, text: false)], now: at(1_100)), [:])
        XCTAssertEqual(store.sessions(), [one])
    }

    func testARecordingThatStillGrowsDoesNot() throws {
        let one = try save(line(10, 20))
        for state in LibraryProcessingState.allCases where state != .ready {
            XCTAssertEqual(try store.clean(recordings: [recording(0, 100, state: state)], now: at(1_100)), [:])
        }
        XCTAssertEqual(store.sessions(), [one])
    }

    func testOneUncoveredLineKeepsAll() throws {
        let one = try save(line(10, 20), line(500, 510))
        XCTAssertEqual(try store.clean(recordings: [recording(0, 100)], now: at(1_100)), [:])
        XCTAssertEqual(store.sessions(), [one])
    }

    func testAnOpenSessionStays() throws {
        let one = try save(ended: false, line(10, 20))
        XCTAssertEqual(try store.clean(recordings: [recording(0, 100)], now: at(1_100)), [:])
        XCTAssertEqual(store.sessions(), [one])
    }

    func testSevenDays() throws {
        let week = 7.0 * 24 * 3_600
        _ = try save(line(10, 20))
        _ = try store.clean(recordings: [], now: at(1_000 + week - 1))
        XCTAssertEqual(store.sessions().count, 1)
        XCTAssertEqual(try store.clean(recordings: [], now: at(1_000 + week)), [:])
        XCTAssertEqual(store.sessions(), [])
    }

    /// The app was killed in a session, so nobody wrote its end.
    func testSevenDaysForASessionWithoutAnEnd() throws {
        _ = try save(ended: false, line(10, 20))
        _ = try store.clean(recordings: [], now: at(20 + 7 * 24 * 3_600))
        XCTAssertEqual(store.sessions(), [])
    }

    func testASessionWithoutTextGoesAtItsEnd() throws {
        _ = try save(LiveLine(start: at(1), end: at(2), text: "", isGap: true))
        _ = try store.clean(recordings: [], now: at(1_001))
        XCTAssertEqual(store.sessions(), [])
    }

    func testDeletingARecordingDeletesItsLines() throws {
        let before = line(10, 20), inside = line(100, 110), after = line(500, 510)
        let one = try save(before, inside, after), all = try save(inside)
        try store.deleteLines(of: [recording(90, 120)])
        XCTAssertEqual(store.sessions().map(\.id), [one.id])
        XCTAssertEqual(store.sessions().first?.lines, [before, after])
        XCTAssertFalse(store.sessions().contains { $0.id == all.id }, "nothing is left of it")
    }

    func testADamagedFileIsKeptAside() throws {
        let one = try save(line(0, 5))
        let bad = root.appendingPathComponent("Live/\(UUID().uuidString).json")
        try Data("{".utf8).write(to: bad)
        XCTAssertEqual(store.sessions(), [one])
        XCTAssertFalse(FileManager.default.fileExists(atPath: bad.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: bad.path + ".damaged"))
        _ = try store.clean(recordings: [], now: Date().addingTimeInterval(8 * 24 * 3_600))
        XCTAssertFalse(FileManager.default.fileExists(atPath: bad.path + ".damaged"), "no live text stays longer than a week")
    }

    /// The MCP and the command-line tool read the same `library.json`.
    func testTheLibraryTheExportAndTheIPhoneDoNotShowIt() async throws {
        let library = try LocalLibraryStore(rootURL: root)
        try await library.upsert(recording(0, 100))
        _ = try save(line(10, 20))
        XCTAssertFalse(String(decoding: try LibraryExport.read(root: root).json(), as: UTF8.self).contains("secret-live-words"))
        let snapshot = try XCTUnwrap(PhoneSnapshot.make(root: root, imported: ImportedPages(folder: root), known: nil))
        XCTAssertFalse(String(decoding: try PhoneLink.encoder.encode(snapshot), as: UTF8.self).contains("secret-live-words"))
        let records = try LocalLibraryStore.readOnlyRecordings(in: root)
        XCTAssertFalse(records.flatMap(\.transcriptSegments).contains { $0.text.contains("secret-live-words") })
        XCTAssertEqual(records.count, 1)
    }

    /// Glasses and files are other devices. Their recordings can have the same time as the Pendant.
    func testARecordingOfAnotherDeviceChangesNothing() throws {
        let session = try save(line(10, 20)), own = recording(8, 30)
        let other = LibraryRecording(title: "Talk", source: .imported, startedAt: own.startedAt, endedAt: own.endedAt, processingState: .ready, transcriptSegments: own.transcriptSegments)
        XCTAssertEqual(try store.clean(recordings: [other], now: at(1_100)), [:])
        try store.deleteLines(of: [other])
        XCTAssertEqual(store.sessions(), [session])
        XCTAssertEqual(try store.clean(recordings: [other, own], now: at(1_100)), [session.id: [own.id]])
    }
}
