import PendantKit
import XCTest
@testable import PendantPhoneTest

final class UploadQueueTests: XCTestCase {
    private var made: MadeUpPages!
    private var file: URL { made.file("confirmed") }

    override func setUpWithError() throws { made = try MadeUpPages() }

    func testA200WithTheSameHashRemovesThePage() throws {
        let page = try made.page(1)
        var queue = try UploadQueue(file: file)
        queue.add([page])
        XCTAssertEqual(queue.waiting, 1)
        XCTAssertEqual(try queue.answered(key: page.key, status: 200, sha256: page.rawPageHash.uppercased()), .confirmed)
        XCTAssertEqual(queue.waiting, 0)
        XCTAssertEqual(queue.next(limit: 4, inFlight: []), [])
    }

    func testEveryOtherAnswerKeepsThePage() throws {
        let page = try made.page(1)
        let answers: [(Int, String?)] = [(200, String(repeating: "0", count: 64)), (200, nil), (401, nil), (409, nil), (500, nil), (500, page.rawPageHash)]
        for (status, hash) in answers {
            var queue = try UploadQueue(file: file)
            queue.add([page])
            try queue.answered(key: page.key, status: status, sha256: hash)
            XCTAssertEqual(queue.waiting, 1, "\(status)")
            var later = try UploadQueue(file: file)
            later.add([page])
            XCTAssertEqual(later.waiting, 1, "\(status) after a new start")
        }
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
        for page in pages[0..<2] { try queue.answered(key: page.key, status: 200, sha256: page.rawPageHash) }

        var later = try UploadQueue(file: file)
        later.add(made.ledger.records)
        XCTAssertEqual(later.next(limit: 10, inFlight: []), Array(pages[2...]))
    }

    func testALostFileOnlySendsPagesAgain() throws {
        let page = try made.page(1)
        var queue = try UploadQueue(file: file)
        queue.add([page])
        try queue.answered(key: page.key, status: 200, sha256: page.rawPageHash)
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
        try queue.answered(key: pages[1].key, status: 200, sha256: pages[1].rawPageHash)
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
        try queue.answered(key: short.key, status: 200, sha256: short.rawPageHash)
        let whole = try made.page(1, bytes: "beginning and end")
        XCTAssertNotEqual(short.rawPageHash, whole.rawPageHash)
        queue.add([whole])
        XCTAssertEqual(queue.next(limit: 4, inFlight: []), [whole])
        XCTAssertEqual(queue.waiting, 1)
        // The late answer for the short page says nothing about the whole one.
        try queue.answered(key: short.key, status: 200, sha256: short.rawPageHash)
        XCTAssertEqual(queue.waiting, 1)
    }

    func testAPageThatComesBackIsListedOnce() throws {
        let pages = try made.pages(0..<2)
        var queue = try UploadQueue(file: file)
        queue.add(pages)
        try queue.answered(key: pages[1].key, status: 200, sha256: pages[1].rawPageHash) // not the first in the list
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

    func testARefusedPageIsNotSentAgainUntilTheNextStartAndDoesNotStopTheOthers() throws {
        let pages = try made.pages(0..<2)
        for status in [400, 409, 413, 422] {
            var queue = try UploadQueue(file: file)
            queue.add(pages)
            XCTAssertEqual(try queue.answered(key: pages[0].key, status: status, sha256: nil), .refused(status))
            XCTAssertEqual(queue.next(limit: 4, inFlight: []), [pages[1]])
            XCTAssertEqual(queue.waiting, 2)
            XCTAssertEqual(queue.refused, 1)
        }
    }

    func testWhatEachAnswerMeans() {
        XCTAssertEqual(UploadAnswer(status: 200, sameHash: true), .confirmed)
        XCTAssertEqual(UploadAnswer(status: 200, sameHash: false), .tryAgain)
        XCTAssertEqual(UploadAnswer(status: 401, sameHash: false), .wrongKey)
        XCTAssertEqual(UploadAnswer(status: 409, sameHash: false), .refused(409))
        for status in [404, 408, 500, 503] { XCTAssertEqual(UploadAnswer(status: status, sameHash: true), .tryAgain) }
    }

    func testAnAnswerForAPageNobodyKnowsChangesNothing() throws {
        var queue = try UploadQueue(file: file)
        queue.add([try made.page(1)])
        try queue.answered(key: "encounter-unknown", status: 200, sha256: "x")
        XCTAssertEqual(queue.waiting, 1)
    }
}
