import XCTest
@testable import PendantPhoneTest

final class EventLogTests: XCTestCase {
    private var made: MadeUpPages!
    private let noon = Date(timeIntervalSince1970: 1_790_000_000)

    override func setUpWithError() throws { made = try MadeUpPages() }

    func testALineHasANumberTheLocalTimeAndTheText() throws {
        var log = try EventLog(folder: made.folder, timeZone: TimeZone(secondsFromGMT: 19_800)!)
        log.add("start", at: noon)
        XCTAssertEqual(log.lines.map(\.text), ["1 2026-09-21T19:43:20+0530 start"])
    }

    func testOneEventIsOneLine() throws {
        var log = try EventLog(folder: made.folder)
        log.add("a\nb\rc", at: noon)
        XCTAssertEqual(log.batch()?.text.split(separator: "\n").count, 1)
    }

    func testLinesAreSentOneTime() throws {
        var log = try EventLog(folder: made.folder)
        log.add("a", at: noon); log.add("b", at: noon)
        let first = try XCTUnwrap(log.batch())
        XCTAssertEqual(first.range, 1...2)
        log.add("c", at: noon) // while the first batch is on its way
        log.sent(through: first.range.upperBound)
        XCTAssertEqual(log.batch()?.range, 3...3)
        log.sent(through: 3)
        XCTAssertNil(log.batch())
    }

    func testNumbersAndWhatWasSentSurviveANewStart() throws {
        var log = try EventLog(folder: made.folder)
        log.add("a", at: noon); log.add("b", at: noon)
        log.sent(through: 1)
        var later = try EventLog(folder: made.folder)
        XCTAssertEqual(later.lines.map(\.number), [1, 2])
        XCTAssertEqual(later.batch()?.range, 2...2)
        later.add("c", at: noon)
        XCTAssertEqual(later.lines.last?.number, 3)
    }

    func testALostLogDoesNotUseOldNumbersAgain() throws {
        var log = try EventLog(folder: made.folder)
        for text in ["a", "b", "c"] { log.add(text, at: noon) }
        log.sent(through: 3)
        try FileManager.default.removeItem(at: made.file(EventLog.fileName))
        var later = try EventLog(folder: made.folder)
        later.add("d", at: noon)
        XCTAssertEqual(later.batch()?.range, 4...4)
    }

    func testTheSizeIsLimitedAndTheNewestLinesStay() throws {
        var log = try EventLog(folder: made.folder, limit: 2_000)
        for n in 1...200 { log.add("event \(n)", at: noon) }
        XCTAssertLessThanOrEqual(try Data(contentsOf: made.file(EventLog.fileName)).count, 2_000)
        XCTAssertEqual(log.lines.last?.number, 200)
        XCTAssertEqual(try EventLog(folder: made.folder).lines, log.lines)
    }

    func testABatchIsSmallerThanTheReceiverAllows() throws {
        var log = try EventLog(folder: made.folder)
        for _ in 0..<3_000 { log.add(String(repeating: "x", count: 100), at: noon) }
        let batch = try XCTUnwrap(log.batch())
        XCTAssertLessThanOrEqual(batch.text.utf8.count, EventLog.batchLimit)
        log.sent(through: batch.range.upperBound)
        XCTAssertEqual(log.batch()?.range.lowerBound, batch.range.upperBound + 1)
    }

    func testALineThatWasCutOffDoesNotSpoilTheNextOne() throws {
        var log = try EventLog(folder: made.folder)
        log.add("a", at: noon)
        let handle = try FileHandle(forWritingTo: made.file(EventLog.fileName))
        try handle.seekToEnd(); try handle.write(contentsOf: Data("2 2026".utf8)); try handle.close()
        var later = try EventLog(folder: made.folder)
        later.add("b", at: noon)
        XCTAssertEqual(try EventLog(folder: made.folder).lines.last?.text.hasSuffix(" b"), true)
    }

    func testALogThatCannotBeOpenedGetsANewFileBesideIt() throws {
        var log = try EventLog.open(in: made.folder)
        log.add("a", at: noon)
        XCTAssertNil(log.note)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: made.file("events.log").path)
        var second = try EventLog.open(in: made.folder)
        XCTAssertTrue(try XCTUnwrap(second.note).hasPrefix("events.log could not be opened ("), second.note ?? "")
        second.add("b", at: noon)
        XCTAssertEqual(second.lines.map(\.number), [1_000_001], "no number is used two times")
        second.sent(through: 1_000_001)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: made.file("events.log").path)
        let later = try EventLog.open(in: made.folder)
        XCTAssertNil(later.note)
        XCTAssertEqual(later.lines, second.lines, "a new start goes on with the newest file")
        XCTAssertNil(later.batch())
    }

    func testOnlyNamesThatSayWhoseItIsAreHidden() {
        for name in ["Pendant", "pendant", "Limitless Pendant", "Limitless"] { XCTAssertFalse(LogText.isPrivate(name), name) }
        for name in ["Somebody's Pendant", "Pendant of Somebody", "Kitchen"] { XCTAssertTrue(LogText.isPrivate(name), name) }
        XCTAssertFalse(LogText.isPrivate(""))
    }

    func testPrivateWordsDoNotGetIntoTheText() {
        let id = UUID()
        let text = LogText.clean("Lost My Pendant \(id) at 100.101.102.103:8765 key \(String(repeating: "ab", count: 32)) page 12 of 2410",
                                 hiding: ["My Pendant", ""])
        for word in ["My Pendant", id.uuidString, "100.101", "abab"] { XCTAssertFalse(text.contains(word), text) }
        XCTAssertTrue(text.hasSuffix("page 12 of 2410"))
    }
}
