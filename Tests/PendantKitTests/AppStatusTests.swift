import Domain
import XCTest
@testable import PendantKit

final class AppStatusTests: XCTestCase {
    private func input(_ connection: PendantClientState = .ready, syncing: Bool = false, waiting: Bool = false,
                       pairing: Bool = false, vault: String? = nil, disk: Int64 = 50_000_000_000,
                       last: String? = nil, setUp: Bool = true) -> AppStatusInput {
        AppStatusInput(connection: connection, isSyncing: syncing, isWaiting: waiting, needsPairingReset: pairing,
                       vaultError: vault, freeDiskBytes: disk, lastProblem: last, isSetUp: setUp)
    }

    // MARK: Status

    func testWhileTheIPhoneCollectsBluetoothDoesNotMatter() {
        func status(_ connection: PendantClientState, syncing: Bool = false, disk: Int64 = .max, phone: AppStatusInput.Phone = .ready) -> AppStatus {
            AppStatus.current(AppStatusInput(connection: connection, isSyncing: syncing, freeDiskBytes: disk, lastProblem: "old", isSetUp: false, phone: phone))
        }
        XCTAssertEqual(status(.disabled), .phoneCollects)
        XCTAssertEqual(status(.unauthorized), .phoneCollects)
        XCTAssertEqual(status(.disabled, syncing: true), .syncing)
        XCTAssertEqual(status(.disabled, phone: .problem("p")), .problem("p"))
        XCTAssertEqual(status(.disabled, disk: 1), .problem(AppStatus.diskProblem))
        XCTAssertEqual(MenuLines.pendant(status: .phoneCollects, isSetUp: false, batteryPercent: nil), "Pendant: the iPhone collects")
        XCTAssertEqual(MenuLines.phone(PhoneContact(), now: Date()), "iPhone: no contact yet")
        var contact = PhoneContact()
        contact.note(newPages: 2, at: Date())
        XCTAssertTrue(MenuLines.phone(contact, now: Date()).hasSuffix(", 2 pages today"))
    }

    func testProblemsComeInTheAgreedOrder() {
        let everything = input(.unauthorized, pairing: true, vault: "vault", disk: 10, last: "sync")
        XCTAssertEqual(AppStatus.current(everything), .problem("Allow Bluetooth for Pendant in System Settings."))
        var i = everything; i.connection = .bluetoothUnavailable
        XCTAssertEqual(AppStatus.current(i), .problem("Bluetooth is off."))
        i.connection = .ready
        XCTAssertEqual(AppStatus.current(i), .problem("Pairing failed. Remove the Pendant in System Settings > Bluetooth, then connect again."))
        i.needsPairingReset = false
        XCTAssertEqual(AppStatus.current(i), .problem("The disk is almost full."))
        i.freeDiskBytes = 1_000_000_000
        XCTAssertEqual(AppStatus.current(i), .problem("vault"))
        i.vaultError = nil
        XCTAssertEqual(AppStatus.current(i), .problem("sync"))
        i.lastProblem = nil
        XCTAssertEqual(AppStatus.current(i), .connected)
    }

    func testPermissionAndBluetoothOffAreToldApart() {
        XCTAssertNotEqual(AppStatus.current(input(.unauthorized)), AppStatus.current(input(.bluetoothUnavailable)))
    }

    func testTheDiskLimitIsBelowOneGigabyte() {
        XCTAssertEqual(AppStatus.current(input(disk: 999_999_999)), .problem("The disk is almost full."))
        XCTAssertEqual(AppStatus.current(input(disk: 1_000_000_000)), .connected)
    }

    func testWithoutAProblemTheStateFollowsTheLinkAndTheSync() {
        XCTAssertEqual(AppStatus.current(input(.ready, syncing: true)), .syncing)
        XCTAssertEqual(AppStatus.current(input(.ready)), .connected)
        XCTAssertEqual(AppStatus.current(input(.connecting, waiting: true)), .outOfRange)
        XCTAssertEqual(AppStatus.current(input(.disconnected)), .outOfRange)
        XCTAssertEqual(AppStatus.current(input(.disabled)), .bluetoothNotUsed)
    }

    func testAfterDisconnectThePendantIsNotCalledOutOfRange() {
        var i = input(.disconnected)
        i.isStopped = true
        XCTAssertEqual(AppStatus.current(i), .disconnected)
        i.connection = .scanning // the user looks for it again
        XCTAssertEqual(AppStatus.current(i), .outOfRange)
        i.connection = .bluetoothUnavailable
        XCTAssertEqual(AppStatus.current(i), .problem("Bluetooth is off."))
        for (status, words, line) in [(AppStatus.disconnected, "Pendant disconnected", "Pendant: disconnected"),
                                      (.bluetoothNotUsed, "Pendant app does not use Bluetooth now", "Pendant: Bluetooth is not in use")] {
            XCTAssertEqual(status.accessibilityLabel, words)
            XCTAssertEqual(MenuLines.pendant(status: status, isSetUp: true, batteryPercent: 50), line)
        }
    }

    func testNoPendantEverSetUpIsNotAProblem() {
        let status = AppStatus.current(input(.disabled, setUp: false))
        XCTAssertEqual(status, .bluetoothNotUsed)
        XCTAssertEqual(MenuLines.pendant(status: status, isSetUp: false, batteryPercent: nil), "Pendant: not set up")
    }

    func testTheIconHasAWordsLabelForEachState() {
        XCTAssertEqual(AppStatus.connected.accessibilityLabel, "Pendant connected")
        XCTAssertEqual(AppStatus.syncing.accessibilityLabel, "Pendant syncing")
        XCTAssertEqual(AppStatus.outOfRange.accessibilityLabel, "Pendant out of range")
        XCTAssertEqual(AppStatus.problem("Bluetooth is off.").accessibilityLabel, "Pendant problem: Bluetooth is off.")
    }

    // MARK: Menu lines

    private let zone = TimeZone(identifier: "Europe/London")!
    private let locale = Locale(identifier: "en_GB")
    private var calendar: Calendar { var c = Calendar(identifier: .gregorian); c.timeZone = zone; return c }
    private func date(_ day: Int, _ hour: Int, _ minute: Int) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
    }

    func testThePendantLine() {
        XCTAssertEqual(MenuLines.pendant(status: .connected, isSetUp: true, batteryPercent: 82), "Pendant: connected, battery 82%")
        XCTAssertEqual(MenuLines.pendant(status: .connected, isSetUp: true, batteryPercent: nil), "Pendant: connected")
        XCTAssertEqual(MenuLines.pendant(status: .syncing, isSetUp: true, batteryPercent: 80), "Pendant: syncing, battery 80%")
        XCTAssertEqual(MenuLines.pendant(status: .outOfRange, isSetUp: true, batteryPercent: nil), "Pendant: out of range")
        XCTAssertEqual(MenuLines.pendant(status: .problem("Bluetooth is off."), isSetUp: true, batteryPercent: 50), "Bluetooth is off.")
    }

    func testTheLastSyncLine() {
        let now = date(19, 18, 0)
        func line(_ last: Date?, _ count: Int) -> String {
            MenuLines.lastSync(lastSuccess: last, importedCount: count, now: now, calendar: calendar, locale: locale, timeZone: zone)
        }
        XCTAssertEqual(line(date(19, 14, 32), 3), "Last sync: 14:32, 3 new recordings")
        XCTAssertEqual(line(date(19, 14, 32), 1), "Last sync: 14:32, 1 new recording")
        XCTAssertEqual(line(date(19, 14, 32), 0), "Last sync: 14:32, no new recordings")
        XCTAssertEqual(line(date(18, 14, 32), 2), "Last sync: 18 Dec, 14:32, 2 new recordings")
        XCTAssertEqual(line(nil, 0), "Last sync: not yet")
    }

    func testTheTimeUsesTheGivenTimeZoneNotTheMac() {
        let utc = date(19, 14, 32)
        let tokyo = TimeZone(identifier: "Asia/Tokyo")!
        XCTAssertEqual(MenuTime.text(utc, now: utc, calendar: calendar, locale: locale, timeZone: tokyo), "23:32")
    }

    // MARK: SecondBrain

    func testSecondBrainLine() {
        let now = date(19, 18, 0)
        func line(_ receipt: ExportReceipt?) -> String {
            SecondBrainLine.text(receipt: receipt, now: now, calendar: calendar, locale: locale, timeZone: zone)
        }
        XCTAssertEqual(line(nil), "SecondBrain: not connected yet")
        XCTAssertEqual(line(.init(importedAt: now.addingTimeInterval(-15 * 60))), "SecondBrain: up to date")
        XCTAssertEqual(line(.init(importedAt: date(19, 14, 32))), "SecondBrain: last update 14:32")
        XCTAssertEqual(line(.init(importedAt: date(17, 14, 32))), "SecondBrain: last update 17 Dec, 14:32")
    }

    func testTheReceiptIsReadFromTheFileAndABadFileMeansNotConnected() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("receipt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        XCTAssertNil(ExportReceipt.read(in: folder)) // missing
        let file = folder.appendingPathComponent("secondbrain.json")
        try Data("not json".utf8).write(to: file)
        XCTAssertNil(ExportReceipt.read(in: folder)) // unreadable
        try Data(#"{"other":1}"#.utf8).write(to: file)
        XCTAssertNil(ExportReceipt.read(in: folder)) // no date
        try Data(#"{"importedAt":"2026-12-19T14:32:00Z"}"#.utf8).write(to: file)
        XCTAssertEqual(ExportReceipt.read(in: folder)?.importedAt, Date(timeIntervalSince1970: 1797690720))
        try Data(#"{"importedAt":"2026-12-19T14:32:00.250Z"}"#.utf8).write(to: file)
        XCTAssertNotNil(ExportReceipt.read(in: folder))
    }

    // MARK: Stale sync alert

    func testTheAlertIsDueAtTheLimitNotBefore() {
        let success = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertFalse(StaleSyncAlert.isDue(now: success.addingTimeInterval(24 * 3600 - 60), lastSuccess: success, lastAlert: nil, limitHours: 24))
        XCTAssertTrue(StaleSyncAlert.isDue(now: success.addingTimeInterval(24 * 3600), lastSuccess: success, lastAlert: nil, limitHours: 24))
    }

    func testOneAlertForEachOutage() {
        let success = Date(timeIntervalSince1970: 1_000_000)
        let late = success.addingTimeInterval(48 * 3600)
        XCTAssertFalse(StaleSyncAlert.isDue(now: late, lastSuccess: success, lastAlert: success.addingTimeInterval(25 * 3600), limitHours: 24))
        // After a new good sync, a new outage can alert again.
        XCTAssertTrue(StaleSyncAlert.isDue(now: late.addingTimeInterval(30 * 3600), lastSuccess: late, lastAlert: success.addingTimeInterval(25 * 3600), limitHours: 24))
    }

    func testNoAlertWhenNoSyncEverWorked() {
        XCTAssertFalse(StaleSyncAlert.isDue(now: Date(), lastSuccess: nil, lastAlert: nil, limitHours: 24))
    }

    // MARK: Refresh gate

    func testTheGateOpensOncePerInterval() {
        let t = Date(timeIntervalSince1970: 5_000)
        XCTAssertTrue(RefreshGate.isDue(now: t, last: nil, interval: 60))
        XCTAssertFalse(RefreshGate.isDue(now: t.addingTimeInterval(59), last: t, interval: 60))
        XCTAssertTrue(RefreshGate.isDue(now: t.addingTimeInterval(60), last: t, interval: 60))
    }

    // MARK: The problem a sync leaves behind

    private func outcome(_ finish: SyncOutcome.Finish, failures: Int = 0, missing: Int = 0, encrypted: Int = 0,
                         reachedEnd: Bool? = nil) -> SyncOutcome {
        SyncOutcome(finish: finish, received: 5, target: 5, failures: failures, missing: missing, encrypted: encrypted,
                    freedPages: 0, freeingEnabled: false, reachedEnd: reachedEnd, oldestPageMissing: false)
    }

    func testASyncThatFailedSetsItsOwnProblem() {
        let attempt = SyncAttempt.completed(outcome(.caughtUp, failures: 2), imported: 0, importFailed: false)
        XCTAssertEqual(attempt.problem(replacing: nil), "2 pages could not be saved.")
    }

    func testAnImportErrorIsUsedWhenTheReadHasNoProblem() {
        let named = SyncAttempt.completed(outcome(.caughtUp), imported: 0, importFailed: true, importError: "Disk full")
        XCTAssertEqual(named.problem(replacing: nil), "Disk full")
        let unnamed = SyncAttempt.completed(outcome(.caughtUp), imported: 0, importFailed: true)
        XCTAssertEqual(unnamed.problem(replacing: nil), "The import into the library failed.")
    }

    func testASuccessfulSyncClearsTheProblem() {
        let attempt = SyncAttempt.completed(outcome(.caughtUp), imported: 1, importFailed: false)
        XCTAssertNil(attempt.problem(replacing: "old"))
    }

    func testAnInterruptedSyncNeitherSetsNorOverwritesAProblem() {
        let attempt = SyncAttempt.completed(outcome(.interrupted), imported: 0, importFailed: false)
        XCTAssertNil(attempt.problem(replacing: nil))
        XCTAssertEqual(attempt.problem(replacing: "old problem"), "old problem")
    }

    func testAnInterruptedSyncWithFailuresKeepsTheOlderProblem() {
        let attempt = SyncAttempt.completed(outcome(.interrupted, failures: 3), imported: 0, importFailed: false)
        XCTAssertEqual(attempt.problem(replacing: "old problem"), "old problem")
        XCTAssertNil(attempt.problem(replacing: nil))
    }

    func testAnInterruptedSyncWhoseImportFailedUsesTheImportError() {
        let attempt = SyncAttempt.completed(outcome(.interrupted, failures: 3), imported: 0, importFailed: true, importError: "Disk full")
        XCTAssertEqual(attempt.problem(replacing: "old problem"), "Disk full")
    }

    // MARK: The saved last sync

    private let t0 = Date(timeIntervalSince1970: 2_000_000)

    func testASuccessSavesTheTimeAndTheCountTogetherAndClearsTheProblem() {
        let before = LastSyncState(lastSuccess: t0, newRecordings: 9, problem: "old")
        let after = before.after(.completed(outcome(.caughtUp), imported: 3, importFailed: false), now: t0.addingTimeInterval(600))
        XCTAssertEqual(after, LastSyncState(lastSuccess: t0.addingTimeInterval(600), newRecordings: 3, problem: nil))
    }

    func testAnInterruptedReadWhoseImportWorkedKeepsTheOldTimeAndCount() {
        let before = LastSyncState(lastSuccess: t0, newRecordings: 9, problem: nil)
        let after = before.after(.completed(outcome(.interrupted), imported: 4, importFailed: false), now: t0.addingTimeInterval(600))
        XCTAssertEqual(after, before)
    }

    func testAFailureKeepsTheTimeAndCountAndSetsTheProblem() {
        let before = LastSyncState(lastSuccess: t0, newRecordings: 9, problem: nil)
        let after = before.after(.completed(outcome(.caughtUp, failures: 1), imported: 0, importFailed: false), now: t0.addingTimeInterval(600))
        XCTAssertEqual(after, LastSyncState(lastSuccess: t0, newRecordings: 9, problem: "1 page could not be saved."))
    }

    func testACompletedReadWithALostPageSetsTheTimeAndTheCountAndShowsItsOwnProblem() {
        let before = LastSyncState(lastSuccess: t0, newRecordings: 9, problem: "old")
        let later = t0.addingTimeInterval(48 * 3600)
        let lost = before.after(.completed(outcome(.idle, missing: 1, reachedEnd: true), imported: 3, importFailed: false), now: later)
        XCTAssertEqual(lost, LastSyncState(lastSuccess: later, newRecordings: 3, problem: "1 page did not arrive. It stays on the Pendant."))
        XCTAssertFalse(StaleSyncAlert.isDue(now: later, lastSuccess: lost.lastSuccess, lastAlert: nil, limitHours: 24))
        let encrypted = before.after(.completed(outcome(.caughtUp, encrypted: 2), imported: 0, importFailed: false), now: later)
        XCTAssertEqual(encrypted, LastSyncState(lastSuccess: later, newRecordings: 0, problem: "2 pages are encrypted and stay on the Pendant."))
    }

    func testACompletedReadWhoseImportFailedKeepsTheOldTime() {
        let before = LastSyncState(lastSuccess: t0, newRecordings: 9, problem: nil)
        let attempt = SyncAttempt.completed(outcome(.caughtUp), imported: 0, importFailed: true, importError: "Disk full")
        XCTAssertFalse(attempt.completedReadAndImport)
        XCTAssertEqual(before.after(attempt, now: t0.addingTimeInterval(600)), LastSyncState(lastSuccess: t0, newRecordings: 9, problem: "Disk full"))
    }

    func testAReadThatDidNotGetToTheEndKeepsTheOldTimeAndSetsTheProblem() {
        let before = LastSyncState(lastSuccess: t0, newRecordings: 9, problem: "old")
        let after = before.after(.completed(outcome(.idle, missing: 2, reachedEnd: false), imported: 1, importFailed: false), now: t0.addingTimeInterval(600))
        XCTAssertEqual(after, LastSyncState(lastSuccess: t0, newRecordings: 9, problem: "2 pages did not arrive. They stay on the Pendant."))
    }

    func testTheStateThatTheInstalledVersionSavedStillLoads() throws {
        let suite = "pendant-test-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Data(#"{"lastSuccess":1000,"newRecordings":2,"problem":"x"}"#.utf8), forKey: LastSyncState.defaultsKey)
        XCTAssertEqual(LastSyncState.load(from: defaults),
                       LastSyncState(lastSuccess: Date(timeIntervalSinceReferenceDate: 1000), newRecordings: 2, problem: "x"))
    }

    func testTheLastSyncIsKeptAcrossLaunches() throws {
        let suite = "pendant-test-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(LastSyncState.load(from: defaults), LastSyncState())
        let saved = LastSyncState(lastSuccess: t0, newRecordings: 2, problem: "Bluetooth is off.")
        saved.save(to: defaults)
        XCTAssertEqual(LastSyncState.load(from: defaults), saved)
    }

    func testAnOldSavedTimeWithoutACountShowsNoCount() {
        let now = date(19, 18, 0)
        let line = MenuLines.lastSync(lastSuccess: date(19, 14, 32), importedCount: nil, now: now, calendar: calendar, locale: locale, timeZone: zone)
        XCTAssertEqual(line, "Last sync: 14:32")
    }

    // MARK: Stale check gate

    func testNoStaleCheckInTheFirstTenMinutesAfterLaunch() {
        var gate = StaleCheckGate(launchedAt: t0)
        XCTAssertFalse(gate.begin(now: t0.addingTimeInterval(599)))
        XCTAssertTrue(gate.begin(now: t0.addingTimeInterval(600)))
    }

    func testOnlyOneStaleCheckRunsAtATime() {
        var gate = StaleCheckGate(launchedAt: t0)
        XCTAssertTrue(gate.begin(now: t0.addingTimeInterval(700)))
        XCTAssertFalse(gate.begin(now: t0.addingTimeInterval(701)))
        gate.end()
        XCTAssertTrue(gate.begin(now: t0.addingTimeInterval(702)))
    }

    func testAWakeStartsANewQuietTime() {
        var gate = StaleCheckGate(launchedAt: t0)
        gate.noteWake(at: t0.addingTimeInterval(10_000))
        XCTAssertFalse(gate.begin(now: t0.addingTimeInterval(10_599)))
        XCTAssertTrue(gate.begin(now: t0.addingTimeInterval(10_600)))
    }

    func testASkippedCheckKnowsWhenTheQuietTimeEnds() {
        var gate = StaleCheckGate(launchedAt: t0)
        XCTAssertEqual(gate.quietRemaining(now: t0.addingTimeInterval(540)), 60)
        XCTAssertFalse(gate.begin(now: t0.addingTimeInterval(540)))
        XCTAssertNil(gate.quietRemaining(now: t0.addingTimeInterval(600)))
        XCTAssertNil(gate.quietRemaining(now: t0.addingTimeInterval(601)))
        gate.noteWake(at: t0.addingTimeInterval(1_000))
        XCTAssertEqual(gate.quietRemaining(now: t0.addingTimeInterval(1_100)), 500)
    }

    func testTheWaitForTheQuietTimeNeverRunsWithoutADelay() {
        var gate = StaleCheckGate(launchedAt: t0)
        // A tiny remainder still waits at least a second, so a retry loop cannot spin.
        XCTAssertEqual(gate.quietRemaining(now: t0.addingTimeInterval(599.9999)), StaleCheckGate.minimumRetrySeconds)
        XCTAssertNil(gate.quietRemaining(now: t0.addingTimeInterval(600)))
        // A check that is already running is not a quiet time: no retry is asked for.
        XCTAssertTrue(gate.begin(now: t0.addingTimeInterval(700)))
        XCTAssertNil(gate.quietRemaining(now: t0.addingTimeInterval(701)))
    }

    func testASyncThatDidNotRunLeavesTheProblemAlone() {
        XCTAssertEqual(SyncAttempt.held.problem(replacing: "old"), "old")
        XCTAssertEqual(SyncAttempt.skipped.problem(replacing: "old"), "old")
        XCTAssertNil(SyncAttempt.skipped.problem(replacing: nil))
    }
}
