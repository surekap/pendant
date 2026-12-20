import PendantKit
import XCTest
@testable import Pendant

final class UploadQueueTests: XCTestCase {
    private var made: MadeUpPages!
    private var file: URL { made.file("confirmed") }

    override func setUpWithError() throws { made = try MadeUpPages() }

    func testA200WithTheSameHashRemovesThePage() throws {
        let page = try made.page(1)
        var queue = try UploadQueue(file: file)
        queue.add([page])
        XCTAssertEqual(queue.waiting, 1)
        XCTAssertEqual(try queue.confirm([page.key: page.rawPageHash.uppercased()]), [page.key])
        XCTAssertEqual(queue.confirmedHash(page.identity), page.rawPageHash)
        XCTAssertEqual(queue.waiting, 0)
        XCTAssertEqual(queue.next(limit: 4, inFlight: []), [])
    }

    func testAnotherHashKeepsThePage() throws {
        let page = try made.page(1)
        var queue = try UploadQueue(file: file)
        queue.add([page])
        XCTAssertEqual(try queue.confirm([page.key: String(repeating: "0", count: 64)]), [])
        XCTAssertEqual(queue.waiting, 1)
        XCTAssertNil(queue.confirmedHash(page.identity))
        var later = try UploadQueue(file: file)
        later.add([page])
        XCTAssertEqual(later.waiting, 1, "after a new start")
    }

    func testTheOldestWaitingPageSaysHowLongTheMacWasNotThere() throws {
        let pages = try made.pages(0..<3)
        var queue = try UploadQueue(file: file)
        XCTAssertNil(queue.oldestWaiting)
        queue.add(pages)
        try queue.confirm([pages[0].key: pages[0].rawPageHash])
        XCTAssertEqual(queue.oldestWaiting, pages[1].receivedAt)
    }

    func testAPageAddedTwiceIsListedOnce() throws {
        let page = try made.page(1)
        var queue = try UploadQueue(file: file)
        XCTAssertEqual(queue.add([page, page]), [page])
        XCTAssertEqual(queue.add([page]), [])
        XCTAssertEqual(queue.waiting, 1)
        XCTAssertEqual(queue.next(limit: 4, inFlight: []), [page])
    }

    func testTheListSurvivesANewStart() throws {
        let pages = try made.pages(0..<5)
        var queue = try UploadQueue(file: file)
        queue.add(pages)
        for page in pages[0..<2] { try queue.confirm([page.key: page.rawPageHash]) }

        var later = try UploadQueue(file: file)
        later.add(made.ledger.records)
        XCTAssertEqual(later.next(limit: 10, inFlight: []), Array(pages[2...]))
    }

    func testALostFileOnlySendsPagesAgain() throws {
        let page = try made.page(1)
        var queue = try UploadQueue(file: file)
        queue.add([page])
        try queue.confirm([page.key: page.rawPageHash])
        try FileManager.default.removeItem(at: file)
        var later = try UploadQueue(file: file)
        later.add(made.ledger.records)
        XCTAssertEqual(later.next(limit: 4, inFlight: []), [page])
    }

    func testALineThatWasCutOffDoesNotSpoilTheNextOne() throws {
        let pages = try made.pages(0..<2)
        try Data("\(pages[0].key) \(pages[0].rawPageHash.prefix(10))".utf8).write(to: file)
        var queue = try UploadQueue(file: file)
        queue.add(pages)
        XCTAssertEqual(queue.waiting, 2)
        try queue.confirm([pages[1].key: pages[1].rawPageHash])
        var later = try UploadQueue(file: file)
        later.add(pages)
        XCTAssertEqual(later.next(limit: 4, inFlight: []), [pages[0]])
    }

    func testAFileThatCannotBeReadIsAnErrorAndNotAnEmptyList() throws {
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        XCTAssertThrowsError(try UploadQueue(file: file))
    }

    func testAPageThatWasCompletedLaterIsSentAgain() throws {
        let short = try made.page(1, bytes: "beginning")
        var queue = try UploadQueue(file: file)
        queue.add([short])
        try queue.confirm([short.key: short.rawPageHash])
        let whole = try made.page(1, bytes: "beginning and end")
        XCTAssertNotEqual(short.rawPageHash, whole.rawPageHash)
        queue.add([whole])
        XCTAssertEqual(queue.next(limit: 4, inFlight: []), [whole])
        XCTAssertEqual(queue.waiting, 1)
        // The late answer for the short page says nothing about the whole one.
        try queue.confirm([short.key: short.rawPageHash])
        XCTAssertEqual(queue.waiting, 1)
    }

    func testAPageThatComesBackIsListedOnce() throws {
        let pages = try made.pages(0..<2)
        var queue = try UploadQueue(file: file)
        queue.add(pages)
        try queue.confirm([pages[1].key: pages[1].rawPageHash]) // not the first in the list
        let whole = try made.page(1, bytes: "page 1 and more")
        queue.add([whole])
        XCTAssertEqual(queue.next(limit: 4, inFlight: []), [pages[0], whole])
    }

    func testNextLeavesOutPagesOnTheirWayAndKeepsTheLimit() throws {
        let pages = try made.pages(0..<6)
        var queue = try UploadQueue(file: file)
        queue.add(pages)
        XCTAssertEqual(queue.next(limit: 2, inFlight: [pages[0].key, pages[2].key]), [pages[1], pages[3]])
        XCTAssertEqual(queue.next(limit: 0, inFlight: []), [])
    }

    func testAPageThatWasSetAsideStillWaitsAndDoesNotStopTheOthers() throws {
        let pages = try made.pages(0..<2)
        var queue = try UploadQueue(file: file)
        queue.add(pages)
        queue.setAside(pages[0].key)
        XCTAssertEqual(queue.next(limit: 4, inFlight: []), [pages[1]])
        XCTAssertEqual(queue.waiting, 2)
        XCTAssertEqual(queue.refused, 1)
        queue.forgetRefusals()
        XCTAssertEqual(queue.next(limit: 4, inFlight: []), pages)
    }

    func testAnAnswerForAPageNobodyKnowsChangesNothing() throws {
        var queue = try UploadQueue(file: file)
        queue.add([try made.page(1)])
        try queue.confirm(["encounter-unknown": "x"])
        XCTAssertEqual(queue.waiting, 1)
    }
}
