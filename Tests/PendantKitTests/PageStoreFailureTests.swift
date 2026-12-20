import Foundation
import XCTest
@testable import PendantKit

/// What a page that could not be stored does to freeing, and what the person sees.
final class PageStoreFailureTests: XCTestCase {
    private let collision = PendantPageLedgerError.payloadCollision(
        identity: PendantPageIdentity(deviceID: "A", sessionID: "1", runID: "1", sequence: 12, pageIndex: 12), existingHash: "a", incomingHash: "b")

    /// The message says that nothing is erased. Two pages with one number also make every other number doubtful.
    func testNothingIsFreedAfterACollision() {
        var coverage = PageCoverage()
        coverage.setRange(oldest: 10, newest: 14)
        var tracker = StoredPageAckTracker()
        for index in 10...11 { coverage.stored(index); tracker.recordStored(index: UInt64(index)) }
        XCTAssertEqual(tracker.freeing(within: coverage), .free(through: 11, pages: 2))
        tracker.recordFailure(PageStoreFailure(collision, index: 12))
        for index in 13...14 { coverage.stored(index); tracker.recordStored(index: UInt64(index)) }
        guard case .skip(let reason, _) = tracker.freeing(within: coverage) else { return XCTFail("freed pages") }
        XCTAssertEqual(reason, "two different pages have the same number")
    }

    /// Its write error must not look like any other failed page, after which earlier pages may be freed.
    func testNothingIsFreedWhenTheSecondPageCouldNotBeKept() {
        let identity = PendantPageIdentity(deviceID: "A", sessionID: "1", runID: "1", sequence: 12, pageIndex: 12)
        let failure = PageStoreFailure(PendantConflictNotKept(identity: identity, writeError: CocoaError(.fileWriteOutOfSpace)), index: 12)
        var coverage = PageCoverage()
        coverage.setRange(oldest: 10, newest: 12)
        var tracker = StoredPageAckTracker()
        for index in 10...11 { coverage.stored(index); tracker.recordStored(index: UInt64(index)) }
        tracker.recordFailure(failure)
        guard case .skip = tracker.freeing(within: coverage) else { return XCTFail("freed pages") }

        let message = failure.message(count: 1)
        XCTAssertFalse(message.contains("Both are kept"))
        XCTAssertTrue(message.contains("could not be saved"))
        XCTAssertTrue(message.contains("nothing more is erased"))
        XCTAssertEqual(PageStoreFailure.messageAfterSavedPage(message), message)
    }

    func testAnotherFailureStillFreesThePagesBeforeIt() {
        var coverage = PageCoverage()
        coverage.setRange(oldest: 10, newest: 12)
        var tracker = StoredPageAckTracker()
        for index in 10...11 { coverage.stored(index); tracker.recordStored(index: UInt64(index)) }
        tracker.recordFailure(PageStoreFailure(CocoaError(.fileWriteOutOfSpace), index: 12))
        XCTAssertEqual(tracker.freeing(within: coverage), .free(through: 11, pages: 2))
    }

    func testTheMessageNamesTheProblem() {
        XCTAssertEqual(PageStoreFailure(collision, index: 12).message(count: 1),
                       "Two different pages from the Pendant have the same number. Both are kept, and nothing more is erased from the Pendant.")
        XCTAssertTrue(PageStoreFailure(CocoaError(.fileWriteOutOfSpace), index: 1).message(count: 3)
            .hasPrefix("Could not store 3 received pendant page(s). Last error: "))
    }

    func testAnIDErrorIsShownAsOne() {
        let idError = PageStoreFailure(PendantIDError.severalPendants(2), index: 1).message(count: 1)
        XCTAssertTrue(PageStoreFailure.isIDMessage(idError))
        XCTAssertEqual(idError, PageStoreFailure.idMessage(PendantIDError.severalPendants(2)))
        XCTAssertTrue(idError.contains(PendantIDError.severalPendants(2).description))
    }

    func testAWaitingClashIsVisibleAfterEverySync() {
        let clash = PageStoreFailure.collisionMessage
        // After a restart, or after a saved page cleared the failure that had replaced it.
        XCTAssertEqual(PageStoreFailure.messageAfterSync(nil, succeeded: true, pagesWait: true), clash)
        XCTAssertEqual(PageStoreFailure.messageAfterSync(nil, succeeded: false, pagesWait: true), clash)
        XCTAssertEqual(PageStoreFailure.messageAfterSync(clash, succeeded: true, pagesWait: true), clash)
        XCTAssertEqual(PageStoreFailure.messageAfterSync("Old.", succeeded: true, pagesWait: true), clash, "a good sync ends the old problem")
        // A person moved the pages out.
        XCTAssertNil(PageStoreFailure.messageAfterSync(clash, succeeded: true, pagesWait: false))
        XCTAssertEqual(PageStoreFailure.messageAfterSync("Disk.", succeeded: false, pagesWait: false), "Disk.")
    }

    func testAClashFolderThatCannotBeReadIsSaid() {
        let unknown = PageStoreFailure.messageAfterSync(nil, succeeded: true, pagesWait: nil)
        XCTAssertEqual(unknown, PageStoreFailure.clashUnknownMessage)
        XCTAssertEqual(PageStoreFailure.messageAfterSync(unknown, succeeded: false, pagesWait: nil), unknown, "said once")
        XCTAssertEqual(PageStoreFailure.messageAfterSync("Disk.", succeeded: false, pagesWait: nil), "Disk. " + PageStoreFailure.clashUnknownMessage)
        XCTAssertNil(PageStoreFailure.messageAfterSync(unknown, succeeded: true, pagesWait: false))
    }

    func testAWaitingClashDoesNotHideACurrentError() {
        let disk = PageStoreFailure(CocoaError(.fileWriteOutOfSpace), index: 1).message(count: 1)
        let id = PageStoreFailure.idMessage(PendantIDError.unreadableFile)
        for problem in [disk, id] {
            let both = PageStoreFailure.messageAfterSync(problem, succeeded: false, pagesWait: true)
            XCTAssertEqual(both, problem + " " + PageStoreFailure.collisionMessage)
            XCTAssertEqual(PageStoreFailure.messageAfterSync(both, succeeded: false, pagesWait: true), both, "said once")
            XCTAssertEqual(PageStoreFailure.messageAfterSavedPage(both), PageStoreFailure.collisionMessage, "only the error is over")
        }
    }

    /// The next page is stored at once. The collision stays in view until a sync succeeds.
    func testASavedPageClearsEveryMessageButACollision() {
        XCTAssertNil(PageStoreFailure.messageAfterSavedPage("Could not store 1 page"))
        XCTAssertNil(PageStoreFailure.messageAfterSavedPage(PageStoreFailure.idMessage(PendantIDError.unreadableFile)))
        XCTAssertEqual(PageStoreFailure.messageAfterSavedPage(PageStoreFailure.collisionMessage), PageStoreFailure.collisionMessage)
    }
}
