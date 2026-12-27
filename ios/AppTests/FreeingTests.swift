import AVFoundation
import Domain
import PendantKit
import XCTest
@testable import Pendant

enum AVAudioPlayerLength { static func of(_ file: URL) throws -> TimeInterval { try AVAudioPlayer(contentsOf: file).duration } }

final class FreeingTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000), day: TimeInterval = 86_400

    private func gate(_ isOn: Bool, _ trip: Bool, silence: TimeInterval? = 0, hours: Double? = 0) -> FreeingGate {
        var settings = FreeingSettings()
        settings.isOn = isOn
        settings.alsoWithoutMac = trip
        return FreeingGate(settings: settings, lastAnswer: silence.map { now.addingTimeInterval(-$0) }, usedPages: hours.map { Int($0 * 3_600 / FreeingGate.secondsOfAPage) })
    }

    func testBothSwitchesAreOffAtFirstAndTheSecondNeedsTheFirst() throws {
        let name = "test-\(UUID().uuidString)", defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        var settings = FreeingSettings(defaults)
        XCTAssertFalse(settings.isOn || settings.alsoWithoutMac)
        settings.alsoWithoutMac = true
        XCTAssertFalse(settings.alsoWithoutMac)
        settings.isOn = true
        XCTAssertFalse(settings.alsoWithoutMac)
        settings.alsoWithoutMac = true
        settings.save(defaults)
        XCTAssertEqual(FreeingSettings(defaults), settings)
        settings.isOn = false
        XCTAssertFalse(settings.alsoWithoutMac)
        settings.isOn = true
        XCTAssertFalse(settings.alsoWithoutMac, "it does not come back by itself")
    }

    func testOnlyTheHashOfTheMacFreesAPage() {
        for trip in [false, true] {
            XCTAssertTrue(gate(true, trip).mayFree(stored: "a", confirmed: "a", at: now))
            XCTAssertFalse(gate(true, trip).mayFree(stored: "a", confirmed: "b", at: now))
            XCTAssertFalse(gate(true, trip).mayFree(stored: "a", confirmed: nil, at: now))
            XCTAssertFalse(gate(false, trip).mayFree(stored: "a", confirmed: "a", at: now))
        }
    }

    func testWithoutTheSecondSwitchAPageThatTheMacDoesNotHaveNeverPasses() {
        for silence in [nil, 0, day, 100 * day] as [TimeInterval?] {
            for hours in [nil, 0, 7, 1_000] as [Double?] {
                XCTAssertFalse(gate(true, false, silence: silence, hours: hours).mayFree(stored: "a", confirmed: nil, at: now))
                XCTAssertFalse(gate(false, true, silence: silence, hours: hours).mayFree(stored: "a", confirmed: nil, at: now))
            }
        }
    }

    func testTheRuleForALongTripNeedsADayWithoutTheMacAndMoreThanSixHours() {
        func passes(_ silence: TimeInterval?, _ hours: Double?) -> Bool { gate(true, true, silence: silence, hours: hours).mayFree(stored: "a", confirmed: nil, at: now) }
        XCTAssertTrue(passes(day, 6.1))
        XCTAssertFalse(passes(day - 1, 6.1))
        XCTAssertFalse(passes(day, 6))
        XCTAssertFalse(passes(nil, 6.1), "the Mac was never there")
        XCTAssertFalse(passes(day, nil), "the Pendant did not say how much it holds")
        XCTAssertFalse(passes(-day, 6.1), "the clock was set back")
    }

    func testTheTestRunsOnlyWhenTheMacHasAllPagesOfTheLastRead() {
        func decide(_ count: Int = 5, used: Int = 20, newestRead: Int = 115, isConfirmed: (Int) -> Bool) -> FreeingTestPlan.Decision {
            FreeingTestPlan.decide(count: count, oldest: 100, used: used, newestRead: newestRead, isConfirmed: isConfirmed)
        }
        XCTAssertEqual(decide { $0 <= 115 }, .free(through: 104), "later pages came during the read")
        for open in [100, 104, 105, 115] {
            guard case .wait = decide(isConfirmed: { $0 != open }) else { return XCTFail("\(open)") }
        }
        guard case .wait = decide(used: 5, isConfirmed: { _ in true }) else { return XCTFail("the newest page must stay") }
        XCTAssertEqual(decide(used: 6, isConfirmed: { _ in true }), .free(through: 104))
        guard case .wait = decide(newestRead: 104, isConfirmed: { _ in true }) else { return XCTFail("too few were read") }
        for count in [-1, 0, 51, 10_000] { guard case .wait = decide(count, used: 20_000, newestRead: 20_000, isConfirmed: { _ in true }) else { return XCTFail("\(count)") } }
    }

    func testCheckpointsNeedTheSwitchTheirOwnTestAndNoStop() {
        for isOn in [false, true] {
            for passed in [false, true] {
                for stopped in [false, true] {
                    XCTAssertEqual(CheckpointRule.isOn(freeing: isOn, testPassed: passed, isStopped: stopped), isOn && passed && !stopped)
                }
            }
        }
    }

    func testTheTestDuringACopyNeedsHalfAnHourOfAudio() {
        XCTAssertNotNil(CheckpointRule.refusal(onPendant: 1_199))
        XCTAssertNil(CheckpointRule.refusal(onPendant: 1_200))
        XCTAssertGreaterThanOrEqual(FreeingGate.audio(inPages: CheckpointRule.fewestForTest), 30 * 60)
    }

    @MainActor
    func testTheTestDuringACopyIsRefusedBeforeTheFirstTest() throws {
        let keys = ["Phone.freeing", "Phone.freeingTestPassed", "Phone.checkpointTestPassed"], defaults = UserDefaults.standard
        let note = Storage.vault.appendingPathComponent("freeing-stopped.json")
        func clean() { keys.forEach(defaults.removeObject); try? FileManager.default.removeItem(at: note) }
        clean()
        defer { clean() }
        try FileManager.default.createDirectory(at: Storage.vault, withIntermediateDirectories: true)
        let model = AppModel(isUnlocked: { true }, request: LaunchRequest([]), makeUploader: { Uploader(journal: $0, makeSession: { _ in URLSession(configuration: .ephemeral) }) })
        model.launched(forBluetooth: true)
        model.askForCopyTest()
        XCTAssertNil(model.copyTestAsked)
        XCTAssertFalse(model.checkpointsAreOn)

        defaults.set(true, forKey: "Phone.freeingTestPassed")
        XCTAssertTrue(model.setFreeing(true, by: "the test"))
        XCTAssertFalse(model.checkpointsAreOn, "the first test says nothing about a command during a read")
        XCTAssertTrue(model.wantsFreeing)
        model.askForCopyTest()
        XCTAssertNotNil(model.copyTestAsked)
        XCTAssertFalse(model.wantsFreeing, "the pages must stay until the test has begun")
        model.cancelCopyTest()
        XCTAssertTrue(model.wantsFreeing)

        defaults.set(true, forKey: "Phone.checkpointTestPassed")
        XCTAssertTrue(model.checkpointsAreOn)
        try Data("{}".utf8).write(to: note)
        XCTAssertFalse(model.checkpointsAreOn)
        try FileManager.default.removeItem(at: note)
        model.checkpointEnded("exact")
        XCTAssertTrue(model.checkpointsAreOn)
        model.checkpointEnded("unknown")
        XCTAssertTrue(model.checkpointWasCut, "the connection ended, and the next read asks for the result")
        model.readBegins()
        XCTAssertFalse(model.checkpointWasCut, "from now on, a note that stays is a problem")
        model.checkpointEnded("wrong")
        XCTAssertFalse(model.checkpointsAreOn, "a wrong result needs a new test")
        defaults.set(true, forKey: "Phone.checkpointTestPassed")
        model.freeingWentWrong()
        XCTAssertFalse(model.checkpointsAreOn, "also when it is seen at the end of a read")
        defaults.set(true, forKey: "Phone.checkpointTestPassed")
        model.setFreeing(false, by: "the test")
        XCTAssertFalse(model.checkpointsAreOn)
    }

    func testARequestForATestDoesNotLastForever() {
        let request = FreeingTestRequest(pages: 5, asked: now, isByPerson: false)
        XCTAssertFalse(request.isOver(at: now))
        XCTAssertFalse(request.isOver(at: now.addingTimeInterval(21_599)))
        XCTAssertTrue(request.isOver(at: now.addingTimeInterval(21_600)))
        XCTAssertTrue(request.isOver(at: now.addingTimeInterval(-1)), "the clock was set back")
    }

    func testAfterAnUnclearResultOnlyThePersonCanTestAgain() {
        func forbidden(_ byPerson: Bool, _ stopped: TimeInterval?) -> Bool {
            FreeingTestRequest(pages: 5, asked: now, isByPerson: byPerson).isForbidden(stopped: stopped.map { now.addingTimeInterval($0) })
        }
        XCTAssertFalse(forbidden(false, nil))
        XCTAssertTrue(forbidden(false, -60))
        XCTAssertFalse(forbidden(true, -60))
        XCTAssertTrue(forbidden(true, 5), "this very request sent the command")
        XCTAssertTrue(forbidden(false, 5))
    }

    func testALaunchArgumentCannotSetWhatIsSaved() throws {
        let name = "test-\(UUID().uuidString)", defaults = try XCTUnwrap(UserDefaults(suiteName: name)), before = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        defer { defaults.setVolatileDomain(before, forName: UserDefaults.argumentDomain); defaults.removePersistentDomain(forName: name) }
        defaults.setVolatileDomain(before.merging(["Phone.freeing": "YES", "Phone.freeingWithoutMac": "YES", "Phone.freeingTestPassed": "YES"]) { $1 }, forName: UserDefaults.argumentDomain)
        XCTAssertTrue(defaults.bool(forKey: "Phone.freeing"), "this is how iOS reads an argument")
        XCTAssertEqual(FreeingSettings(defaults), FreeingSettings())
        XCTAssertNil(defaults.saved("Phone.freeingTestPassed"))
    }

    @MainActor
    func testTheSwitchNeedsATestAndNoStop() throws {
        let keys = ["Phone.freeing", "Phone.freeingWithoutMac", "Phone.freeingTestPassed", "Phone.freeTestRequest"], defaults = UserDefaults.standard
        let note = Storage.vault.appendingPathComponent("freeing-stopped.json")
        func clean() { keys.forEach(defaults.removeObject); try? FileManager.default.removeItem(at: note) }
        clean()
        defer { clean() }
        try FileManager.default.createDirectory(at: Storage.vault, withIntermediateDirectories: true)
        func start(_ arguments: [String] = []) -> AppModel {
            let model = AppModel(isUnlocked: { true }, request: LaunchRequest(arguments), makeUploader: { Uploader(journal: $0, makeSession: { _ in URLSession(configuration: .ephemeral) }) })
            model.launched(forBluetooth: true)
            return model
        }
        XCTAssertFalse(start(["--set-freeing", "on"]).freeing.isOn, "no test")
        defaults.set(true, forKey: "Phone.freeing")
        XCTAssertFalse(start().freeing.isOn, "an older app saved it without a test")
        XCTAssertFalse(defaults.bool(forKey: "Phone.freeing"))
        defaults.set(true, forKey: "Phone.freeingTestPassed")
        try Data("{}".utf8).write(to: note)
        let stopped = start(["--set-freeing", "on"])
        XCTAssertFalse(stopped.freeing.isOn, "stopped")
        XCTAssertNotNil(stopped.freeingProblem)
        XCTAssertNil(start(["--free-test", "5"]).freeTest, "a second command needs the person")
        try FileManager.default.removeItem(at: note)
        let good = start(["--set-freeing", "on"])
        XCTAssertTrue(good.freeing.isOn)
        XCTAssertFalse(good.freeing.alsoWithoutMac)
        XCTAssertTrue(start().freeing.isOn, "it stays on")
        XCTAssertFalse(start(["--set-freeing", "off"]).freeing.isOn)
        let asked = start(["--free-test", "5"])
        XCTAssertEqual(asked.freeTest?.pages, 5)
        XCTAssertEqual(start().freeTest, asked.freeTest, "it waits over a new start")
    }

    /// The client writes the note before each delete command, and removes it when the Pendant did exactly what was asked.
    @MainActor
    func testANormalFreeingGivesNoNoticeAndARealStopGivesOne() async throws {
        let defaults = UserDefaults.standard, given = "Phone.noticesGiven", note = Storage.vault.appendingPathComponent("freeing-stopped.json")
        func clean() { defaults.removeObject(forKey: given); try? FileManager.default.removeItem(at: note) }
        clean()
        defer { clean() }
        try FileManager.default.createDirectory(at: Storage.vault, withIntermediateDirectories: true)
        // Without a saved ID, the app makes no Bluetooth client.
        let store = PendantIDStore(folder: Storage.library)
        if try store.saved() == nil {
            _ = try store.resolve(vaultIDs: [], connected: UUID().uuidString)
            addTeardownBlock { try FileManager.default.removeItem(at: Storage.library.appendingPathComponent(PendantIDStore.fileName)) }
        }
        func start() -> AppModel {
            let model = AppModel(isUnlocked: { true }, request: LaunchRequest([]), makeUploader: { Uploader(journal: $0, makeSession: { _ in URLSession(configuration: .ephemeral) }) })
            model.launched(forBluetooth: true)
            return model
        }
        func isGiven() -> Bool { defaults.stringArray(forKey: given)?.contains("freeing") ?? false }

        let model = start()
        let collector = try XCTUnwrap(model.collector)
        await collector.whileBusy {
            try? Data("{}".utf8).write(to: note)
            model.refresh() // each event of Bluetooth does this
            XCTAssertFalse(isGiven(), "the command still runs")
            XCTAssertFalse(model.allProblems.contains { $0.contains("did not confirm") }, "also not on the screen")
            try? FileManager.default.removeItem(at: note)
        }
        XCTAssertFalse(isGiven(), "it went well")

        await collector.whileBusy { try? Data("{}".utf8).write(to: note) }
        XCTAssertTrue(isGiven(), "the note is still there at the end, and no other event is necessary")
        await collector.whileBusy {
            model.refresh()
            XCTAssertTrue(isGiven(), "a later sync does not take it back while it runs")
            XCTAssertTrue(model.allProblems.contains { $0.contains("did not confirm") })
        }

        defaults.removeObject(forKey: given)
        let later = start()
        XCTAssertTrue(isGiven(), "the app ended during the command, and no Pendant is there")
        XCTAssertNotNil(later.freeingProblem)
    }
}

final class SignatureTests: XCTestCase {
    func testTheEndOfTheSignatureComesFromTheProfile() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let list = try PropertyListSerialization.data(fromPropertyList: ["CreationDate": start, "ExpirationDate": start.addingTimeInterval(7 * 86_400)], format: .xml, options: 0)
        let found = try XCTUnwrap(Signature(Data([0x30, 0x82, 0xFF]) + list + Data([0xFF, 0x00])))
        XCTAssertEqual(found.end, start.addingTimeInterval(7 * 86_400))
        XCTAssertEqual(found.warning, start.addingTimeInterval(4 * 86_400))
        XCTAssertEqual(Signature(start: start, end: start.addingTimeInterval(365 * 86_400)).warning, start.addingTimeInterval(351 * 86_400))
        XCTAssertNil(Signature(Data("no profile".utf8)))
    }
}
