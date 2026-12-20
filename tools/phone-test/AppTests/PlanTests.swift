import PendantKit
import XCTest
@testable import PendantPhoneTest

final class PlanTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)

    // MARK: What to do at a wake

    func testTheOrderOfTheSteps() {
        func step(unlocked: Bool = true, id: Bool = true, differs: Bool = false, remembered: Bool = true) -> WakePlan.Step {
            WakePlan.step(unlocked: unlocked, hasSavedID: id, idDiffers: differs, remembersPendant: remembered)
        }
        XCTAssertEqual(step(unlocked: false), .waitForFirstUnlock)
        XCTAssertEqual(step(id: false), .getTheID)
        XCTAssertEqual(step(id: false, remembered: false), .getTheID)
        XCTAssertEqual(step(differs: true), .stopIDDiffers)
        XCTAssertEqual(step(remembered: false), .addPendant)
        XCTAssertEqual(step(), .collect)
    }

    // MARK: The Pendant ID

    func testTheIDFromTheMacIsSavedOnAnEmptyLibrary() throws {
        let made = try MadeUpPages()
        let store = PendantIDStore(folder: made.folder)
        XCTAssertEqual(try PendantIdentity.settle(store, pageIDs: [], fromMac: "test-id"), .same)
        XCTAssertEqual(try store.saved(), "test-id")
        XCTAssertEqual(try PendantIdentity.settle(store, pageIDs: ["test-id"], fromMac: "test-id"), .same)
    }

    func testAnotherIDFromTheMacIsNeverSaved() throws {
        let made = try MadeUpPages()
        let store = PendantIDStore(folder: made.folder)
        _ = try PendantIdentity.settle(store, pageIDs: [], fromMac: "test-id")
        XCTAssertEqual(try PendantIdentity.settle(store, pageIDs: [], fromMac: "other-id"), .differs)
        XCTAssertEqual(try store.saved(), "test-id")
    }

    func testStoredPagesWithoutASavedIDAreNotGivenANewOne() throws {
        let made = try MadeUpPages()
        let store = PendantIDStore(folder: made.folder)
        XCTAssertEqual(try PendantIdentity.settle(store, pageIDs: ["old-id"], fromMac: "test-id"), .differs)
    }

    func testABadIDIsAnError() throws {
        let made = try MadeUpPages()
        XCTAssertThrowsError(try PendantIdentity.settle(PendantIDStore(folder: made.folder), pageIDs: [], fromMac: "../x"))
    }

    // MARK: Syncs

    func testEachNewConnectionGivesOneSync() {
        var plan = SyncPlan()
        XCTAssertFalse(plan.begin(now))
        plan.becameReady()
        XCTAssertTrue(plan.begin(now))
        XCTAssertFalse(plan.begin(now), "one runs already")
        plan.ended(complete: true, at: now)
        XCTAssertFalse(plan.begin(now.addingTimeInterval(86_400)), "live pages arrive by themselves")
        plan.becameReady()
        XCTAssertTrue(plan.begin(now))
    }

    func testASyncThatEndedEarlyWaitsLongerEachTime() {
        var plan = SyncPlan(), time = now, pauses: [TimeInterval] = []
        plan.becameReady()
        for _ in 0..<6 {
            XCTAssertTrue(plan.begin(time))
            plan.ended(complete: false, at: time)
            XCTAssertFalse(plan.begin(time), "no tight loop")
            let next = plan.nextTry!
            pauses.append(next.timeIntervalSince(time))
            time = next
        }
        XCTAssertEqual(pauses, [60, 120, 300, 900, 900, 900])
        XCTAssertTrue(plan.begin(time))
        plan.ended(complete: true, at: time)
        XCTAssertNil(plan.nextTry)
    }

    func testANewConnectionDuringASyncIsNotForgotten() {
        var plan = SyncPlan()
        plan.becameReady()
        XCTAssertTrue(plan.begin(now))
        plan.becameReady() // the link was lost and came back
        plan.ended(complete: false, at: now)
        XCTAssertTrue(plan.begin(now))
    }

    func testThePersonCanStartASyncButNotTwoAtOnce() {
        var plan = SyncPlan()
        XCTAssertTrue(plan.begin(now, asked: true))
        XCTAssertFalse(plan.begin(now, asked: true))
    }

    // MARK: Pause after network errors

    func testThePauseGrowsAndOneGroupOfErrorsCountsOnce() {
        var pause = RetryPause(), time = now, seen: [TimeInterval] = []
        for _ in 0..<7 {
            pause.failed(at: time)
            pause.failed(at: time.addingTimeInterval(1)) // the other uploads of the same group
            XCTAssertFalse(pause.isOver(at: time))
            seen.append(pause.until!.timeIntervalSince(time))
            time = pause.until!
            XCTAssertTrue(pause.isOver(at: time))
        }
        XCTAssertEqual(seen, [30, 60, 120, 300, 900, 1_800, 1_800])
        pause.reset()
        XCTAssertTrue(pause.isOver(at: now))
        pause.failed(at: now)
        XCTAssertEqual(pause.until, now.addingTimeInterval(30))
    }

    // MARK: Groups

    func testAGroupOfPagesGivesOneLine() {
        var group = PageGroup()
        XCTAssertNil(group.add([7, 5], at: now))
        XCTAssertNil(group.add([6], at: now.addingTimeInterval(10)))
        let line = group.add([20], at: now.addingTimeInterval(200)) // after a quiet time
        XCTAssertEqual(line, "pages new=3 first=5 last=7 seconds=10")
        XCTAssertEqual(group.finish(), "pages new=1 first=20 last=20 seconds=0")
        XCTAssertNil(group.finish())
    }

    func testALongGroupIsWrittenInParts() {
        var group = PageGroup(), lines = 0
        for n in 0..<200 where group.add([n], at: now.addingTimeInterval(Double(n) * 10)) != nil { lines += 1 }
        XCTAssertGreaterThanOrEqual(lines, 2)
        XCTAssertLessThan(lines, 10)
    }

    func testTheTallyCountsEachKind() {
        var tally = UploadTally()
        XCTAssertNil(tally.finish())
        tally.note("confirmed", page: 3); tally.note("confirmed", page: 9); tally.note("no-connection", page: 4)
        XCTAssertEqual(tally.finish(), "uploads confirmed=2 no-connection=1 first=3 last=9")
        XCTAssertNil(tally.finish())
    }

    func testUploadsWithoutAnAnswerGiveALineNowAndThen() {
        var watch = SilenceWatch()
        func seconds(_ after: TimeInterval, open: Int = 3) -> Int? { watch.check(open: open, at: now.addingTimeInterval(after)) }
        XCTAssertNil(seconds(0))
        XCTAssertNil(seconds(299))
        XCTAssertEqual(seconds(300), 300)
        XCTAssertNil(seconds(330))
        XCTAssertEqual(seconds(2_100), 2_100)
        watch.answerCame()
        XCTAssertNil(seconds(2_130))
        XCTAssertNil(seconds(2_400, open: 0))
        XCTAssertNil(seconds(9_000), "the time counts from the next upload")
    }

    func testTheLogDoesNotKeepTheAppAwakeInTheBackground() {
        XCTAssertTrue(LogPace.maySend(onScreen: false, last: nil, at: now))
        XCTAssertFalse(LogPace.maySend(onScreen: false, last: now, at: now.addingTimeInterval(1)))
        XCTAssertFalse(LogPace.maySend(onScreen: false, last: now, at: now.addingTimeInterval(899)))
        XCTAssertTrue(LogPace.maySend(onScreen: false, last: now, at: now.addingTimeInterval(900)))
        XCTAssertTrue(LogPace.maySend(onScreen: true, last: now, at: now.addingTimeInterval(1)))
        XCTAssertTrue(LogPace.maySend(onScreen: false, last: now, at: now.addingTimeInterval(-60)), "the clock was set back")
    }

    // MARK: Time asleep

    func testALongGapMeansThatTheAppWasSuspended() {
        var clock = AwakeClock(now)
        XCTAssertNil(clock.seen(now.addingTimeInterval(31)))
        XCTAssertEqual(clock.seen(now.addingTimeInterval(631)), 600)
        XCTAssertNil(clock.seen(now.addingTimeInterval(630)), "a clock that was set back is no sleep")
    }

    // MARK: Notices

    func testANoticeIsGivenOneTimeUntilTheProblemIsOver() {
        var book = NoticeBook(given: [])
        XCTAssertEqual(book.update([.wrongKey]), .init(give: [.wrongKey], take: []))
        XCTAssertEqual(book.update([.wrongKey, .pairing]), .init(give: [.pairing], take: []))
        XCTAssertEqual(book.update([.pairing]), .init(give: [], take: [.wrongKey]))
        XCTAssertEqual(book.update([.wrongKey, .pairing]), .init(give: [.wrongKey], take: []))
        var later = NoticeBook(given: book.given) // a new start in the background
        XCTAssertEqual(later.update([.wrongKey, .pairing]), .init(give: [], take: []))
    }

    // MARK: First unlock

    func testTheFirstUnlockIsSeenInAFileThatCanBeRead() throws {
        let made = try MadeUpPages()
        let mark = made.file("unlocked")
        XCTAssertTrue(FirstUnlock.isOver(mark: mark), "the very first start is by a person")
        XCTAssertTrue(FirstUnlock.isOver(mark: mark))
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: mark.path) // like before the first unlock
        XCTAssertFalse(FirstUnlock.isOver(mark: mark))
    }
}
