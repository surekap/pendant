import PendantKit
import XCTest
@testable import Pendant

final class PlanTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)

    // MARK: What the screen says about a copy

    func testTheProgressOfACopy() {
        XCTAssertEqual(CopyProgress(received: 0, onPendant: nil).text, "starting")
        XCTAssertNil(CopyProgress(received: 0, onPendant: nil).share)
        let half = CopyProgress(received: 5_700, onPendant: 11_400)
        XCTAssertEqual(half.text, "50% (\(ClockTime.minutes(FreeingGate.audio(inPages: 5_700))) of \(ClockTime.minutes(FreeingGate.audio(inPages: 11_400))))")
        XCTAssertEqual(half.share, 0.5)
        // The Pendant records on while it is read, so more pages than expected can come. Not ready is never "100%".
        XCTAssertEqual(CopyProgress(received: 120, onPendant: 100).share, 0.99)
        XCTAssertEqual(CopyProgress(received: 5, onPendant: 0).text, "starting")
    }

    func testPagesThatWereFreedDuringTheCopyAreDone() {
        let copy = CopyProgress(received: 500, onPendant: 1_000, freed: 400)
        XCTAssertEqual(copy.share, 500.0 / 1_400)
        XCTAssertEqual(copy.text, "35% (\(ClockTime.minutes(FreeingGate.audio(inPages: 500))) of \(ClockTime.minutes(FreeingGate.audio(inPages: 1_400))))")
        XCTAssertNil(CopyProgress(received: 500, onPendant: nil, freed: 400).share)
    }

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

    func testFailedSyncsOnOneConnectionGoOnEachHour() {
        var plan = SyncPlan(), time = now, pauses: [TimeInterval] = []
        plan.becameReady()
        for _ in 0..<6 {
            XCTAssertTrue(plan.begin(time))
            plan.ended(complete: false, at: time)
            XCTAssertFalse(plan.begin(time), "no tight loop")
            guard let next = plan.nextTry else { return XCTFail("no next try") }
            pauses.append(next.timeIntervalSince(time))
            time = next
        }
        XCTAssertEqual(pauses, [60, 120, 300, 3_600, 3_600, 3_600])
    }

    func testAReadThatEndedEarlyGoesOnAtOnceOnlyWhenItFreedPages() {
        var plan = SyncPlan()
        plan.becameReady()
        XCTAssertTrue(plan.begin(now))
        plan.ended(complete: false, freed: 20, at: now)
        XCTAssertEqual(plan.nextTry, now)
        XCTAssertTrue(plan.begin(now), "the next read begins after the freed pages")
        plan.ended(complete: false, freed: 0, at: now)
        XCTAssertEqual(plan.nextTry, now.addingTimeInterval(60))
        XCTAssertFalse(plan.begin(now))
        XCTAssertTrue(plan.begin(now.addingTimeInterval(60)))
        plan.ended(complete: true, freed: 20, at: now.addingTimeInterval(70))
        XCTAssertNil(plan.nextTry)
    }

    func testABacklogThatStoppedAfterACheckpointGoesOnAtOnceAndALostPageEndsIt() {
        func read(missing: Int, during: Int) -> SyncOutcome {
            SyncOutcome(SyncReadEnd(reportFinish: "idle", batchNeeded: true, batchRan: true, batchTarget: 10_000, planTarget: nil, pagesReceived: 101,
                                    statusArrived: true, failures: 0, missing: missing, encrypted: 0, freedPages: during, freeingEnabled: true,
                                    reachedEnd: true, oldestPageMissing: false, freedDuringRead: during))
        }
        var plan = SyncPlan()
        plan.becameReady()
        XCTAssertTrue(plan.begin(now))
        plan.ended(read(missing: 9_880, during: 100), freed: 100, at: now)
        XCTAssertTrue(plan.begin(now), "the backlog goes on after the freed pages")
        // Now the oldest page is the lost one. Nothing can be freed any more, so the reads end.
        plan.ended(read(missing: 1, during: 0), freed: 0, at: now)
        XCTAssertNil(plan.nextTry)
        XCTAssertFalse(plan.begin(now.addingTimeInterval(86_400)))
        plan.becameReady()
        XCTAssertTrue(plan.begin(now))
        plan.ended(nil, freed: 100, at: now)
        XCTAssertEqual(plan.nextTry, now.addingTimeInterval(60), "no read ran, so the number is an old one")
    }

    func testANewConnectionOrThePersonStartsWithShortPausesAgain() {
        for asked in [false, true] {
            var plan = SyncPlan(), time = now
            plan.becameReady()
            for _ in 0..<5 { XCTAssertTrue(plan.begin(time)); plan.ended(complete: false, at: time); time = plan.nextTry ?? time }
            let soon = time.addingTimeInterval(-3_000)
            XCTAssertFalse(plan.begin(soon))
            if !asked { plan.becameReady() }
            XCTAssertTrue(plan.begin(soon, asked: asked))
            plan.ended(complete: false, at: soon)
            XCTAssertEqual(plan.nextTry, soon.addingTimeInterval(60))
        }
    }

    func testTheFirstNewPageOfASyncIsSeenAfterTheCountersWereReset() {
        var first = FirstNewPage(received: 900, new: 5)
        first.see(received: 900, new: 5, at: now) // still the numbers of the sync before
        XCTAssertNil(first.date)
        first.see(received: 0, new: 0, at: now)
        first.see(received: 40, new: 0, at: now.addingTimeInterval(1))
        XCTAssertNil(first.date)
        first.see(received: 41, new: 1, at: now.addingTimeInterval(2))
        first.see(received: 60, new: 9, at: now.addingTimeInterval(3))
        XCTAssertEqual(first.date, now.addingTimeInterval(2))
        XCTAssertEqual(first.readBefore, 40)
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
        XCTAssertFalse(LogPace.maySend(onScreen: true, isICloud: true, last: now, at: now.addingTimeInterval(299)), "each log is a message of its own")
        XCTAssertTrue(LogPace.maySend(onScreen: true, isICloud: true, last: now, at: now.addingTimeInterval(300)))
    }

    // MARK: Before iOS suspends the app

    func testTheNotesAreWrittenWhenItIsQuietOrTheTimeEnds() {
        func write(_ after: TimeInterval, busy: Bool = false, remaining: TimeInterval = 25) -> Bool {
            BeforeSleep.isOver(lastEvent: now, isBusy: busy, remaining: remaining, at: now.addingTimeInterval(after))
        }
        XCTAssertFalse(write(1))
        XCTAssertTrue(write(BeforeSleep.quiet))
        XCTAssertFalse(write(BeforeSleep.quiet, busy: true), "pages are still looked up")
        XCTAssertTrue(write(1, busy: true, remaining: 5))
        XCTAssertTrue(BeforeSleep.mayWrite(last: nil, at: now))
        XCTAssertFalse(BeforeSleep.mayWrite(last: now, at: now.addingTimeInterval(59)), "many short wakes do not fill the log")
        XCTAssertTrue(BeforeSleep.mayWrite(last: now, at: now.addingTimeInterval(60)))
    }

    // MARK: The network

    func testTheNetworkInTheLog() {
        func text(_ ok: Bool = true, wifi: Bool = false, mobile: Bool = false, expensive: Bool = false, constrained: Bool = false) -> String {
            NetworkFacts(isConnected: ok, usesWiFi: wifi, usesMobile: mobile, isExpensive: expensive, isConstrained: constrained).text
        }
        XCTAssertEqual(text(wifi: true), "network=wifi expensive=no constrained=no")
        XCTAssertEqual(text(mobile: true, expensive: true, constrained: true), "network=mobile expensive=yes constrained=yes")
        XCTAssertEqual(text(), "network=other expensive=no constrained=no")
        XCTAssertEqual(text(false, wifi: true), "network=none")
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

    func testANoticeStaysGivenWhileNobodyKnowsIfItIsOver() {
        var book = NoticeBook(given: [])
        XCTAssertEqual(book.update([.storedPages, .storageLow]).give, [.storedPages, .storageLow])
        var later = NoticeBook(given: book.given) // a new start
        XCTAssertEqual(later.update([], unknown: [.storedPages, .storageLow, .freeing]), .init(give: [], take: []))
        XCTAssertEqual(later.update([.storedPages], unknown: [.storedPages]), .init(give: [], take: [.storageLow]), "the same page fails at each read")
        XCTAssertEqual(later.update([]), .init(give: [], take: [.storedPages]))
    }

    func testWhatIsKnownAboutTheFreeing() {
        for (hasProblem, wasRead) in [(true, true), (true, false), (false, true), (false, false)] {
            XCTAssertNil(Notice.freeing(hasProblem: hasProblem, isBusy: true, wasRead: wasRead))
        }
        XCTAssertEqual(Notice.freeing(hasProblem: true, isBusy: false, wasRead: false), true, "also when the Pendant is away")
        XCTAssertEqual(Notice.freeing(hasProblem: true, isBusy: false, wasRead: true), true)
        XCTAssertEqual(Notice.freeing(hasProblem: false, isBusy: false, wasRead: true), false)
        XCTAssertNil(Notice.freeing(hasProblem: false, isBusy: false, wasRead: false), "an unreadable page is known only after a read")
    }

    // MARK: Notices that come with time

    func testWhenTheTimedNoticesCome() {
        func at(_ hours: Double) -> Date { now.addingTimeInterval(hours * 3_600) }
        XCTAssertEqual(TimedNotice.dates(lastCopy: nil, oldestWaiting: nil, lastConfirmed: now, bluetoothOffSince: nil, signature: nil), [:])
        XCTAssertEqual(TimedNotice.dates(lastCopy: at(1), oldestWaiting: at(2), lastConfirmed: at(3), bluetoothOffSince: at(4), signature: Signature(start: now, end: at(7 * 24))),
                       [.noCopy: at(25), .macAway: at(27), .bluetoothOff: at(5), .signature: at(4 * 24)])
        XCTAssertEqual(TimedNotice.dates(lastCopy: nil, oldestWaiting: at(5), lastConfirmed: at(3), bluetoothOffSince: nil, signature: nil), [.macAway: at(29)],
                       "the audio itself must wait for a day")
    }

    func testATimedNoticeIsGivenToTheSystemOnlyWhenItsTimeMoves() {
        var book = TimedBook(given: [:])
        XCTAssertEqual(book.update([.noCopy: now]), [TimedNotice.noCopy: Date?.some(now)])
        XCTAssertEqual(book.update([.noCopy: now.addingTimeInterval(899)]), [:])
        var later = TimedBook(given: book.given)
        XCTAssertEqual(later.update([.noCopy: now.addingTimeInterval(900)]), [TimedNotice.noCopy: Date?.some(now.addingTimeInterval(900))])
        XCTAssertEqual(later.update([:]), [TimedNotice.noCopy: Date?.none])
        XCTAssertEqual(later.update([:]), [:])
    }

    func testTheWarningAboutSpaceDoesNotComeAndGo() {
        func notice(_ megabytes: Int64?, _ before: Set<Notice> = []) -> Notice? { SpaceWatch.notice(free: megabytes.map { $0 * 1_000_000 }, before: before) }
        XCTAssertNil(notice(nil))
        XCTAssertNil(notice(1_001))
        XCTAssertEqual(notice(999), .storageLow)
        XCTAssertEqual(notice(1_100, [.storageLow]), .storageLow)
        XCTAssertNil(notice(1_500, [.storageLow]))
        XCTAssertEqual(notice(199), .storageFull)
        XCTAssertEqual(notice(250, [.storageFull]), .storageFull)
        XCTAssertEqual(notice(300, [.storageFull]), .storageLow)
    }

    func testTheTextsSpeakOfTheIPhone() {
        XCTAssertEqual(PhoneText.of("Page 3 is not on this Mac, so it stays on the pendant."), "Page 3 is not on this iPhone, so it stays on the Pendant.")
        XCTAssertEqual(PhoneText.of("Remove it under System Settings > Bluetooth"), "Remove it under Settings > Bluetooth")
    }
}
