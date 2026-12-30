import Domain
import XCTest
@testable import Pendant
@testable import PendantKit

final class WaysTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func silent(for seconds: TimeInterval, mac: String? = "mac") -> Ways {
        var ways = Ways()
        ways.answered(mac: mac)
        ways.wasSilent(at: now.addingTimeInterval(-seconds))
        ways.wasSilent(at: now)
        return ways
    }

    func testICloudHelpsAfterFifteenMinutesOfSilence() {
        XCTAssertEqual(silent(for: 899).step(isAllowed: true, status: nil), .nothing)
        let ways = silent(for: 900)
        XCTAssertEqual(ways.step(isAllowed: true, status: nil), .openICloud)
        XCTAssertEqual(ways.step(isAllowed: true, status: .starting), .nothing)
        XCTAssertEqual(ways.step(isAllowed: true, status: .waitsForAnswer), .useICloud)
        XCTAssertEqual(ways.step(isAllowed: true, status: .ready), .useICloud)
        for status in [CloudStatus.notReachable, .otherMac, .macIsOff, .noAccount, .keyIsComing, .noKeychain, .full, .stopped("x")] {
            XCTAssertEqual(ways.step(isAllowed: true, status: status), .nothing, "\(status)")
        }
        XCTAssertEqual(ways.step(isAllowed: false, status: nil), .nothing, "the person turned it off")
        XCTAssertEqual(ways.step(isAllowed: false, status: .ready), .closeICloud)
    }

    func testAMacWithoutICloudAndARefusedKeyNeverChangeTheWay() {
        XCTAssertEqual(silent(for: 90_000, mac: nil).step(isAllowed: true, status: nil), .nothing)
        var ways = silent(for: 90_000)
        ways.refused()
        ways.wasSilent(at: now)
        ways.wasSilent(at: now.addingTimeInterval(90_000))
        XCTAssertEqual(ways.step(isAllowed: true, status: nil), .nothing, "the person removed this iPhone on the Mac")
        ways.answered(mac: "mac")
        XCTAssertFalse(ways.isRefused, "only a good answer over Tailscale ends this")
    }

    func testOneOldErrorIsNoLongSilence() {
        var ways = Ways()
        ways.answered(mac: "mac")
        ways.wasSilent(at: now.addingTimeInterval(-36_000)) // then iOS suspended the app
        XCTAssertEqual(ways.step(isAllowed: true, status: nil), .nothing)
        ways.isThere()
        ways.wasSilent(at: now)
        XCTAssertEqual(ways.step(isAllowed: true, status: nil), .nothing, "an answer came between them")
        XCTAssertEqual(silent(for: -5_000).step(isAllowed: true, status: nil), .nothing, "the clock was changed")
    }

    func testItGoesBackWhenICloudCannotHelp() {
        var ways = silent(for: 900)
        ways.changed(toICloud: true)
        for status in [CloudStatus.starting, .ready, .waitsForAnswer, .full, .notReachable] { XCTAssertEqual(ways.step(isAllowed: true, status: status), .nothing, "\(status)") }
        for status in [CloudStatus.otherMac, .macIsOff, .noAccount, .stopped("x")] { XCTAssertEqual(ways.step(isAllowed: true, status: status), .useCode, "\(status)") }
        XCTAssertEqual(ways.step(isAllowed: true, status: nil), .useCode)
        XCTAssertEqual(ways.step(isAllowed: false, status: .ready), .useCode)
    }

    func testTheStateIsThereAfterANewStart() throws {
        let settings = try XCTUnwrap(UserDefaults(suiteName: "WaysTests"))
        defer { settings.removePersistentDomain(forName: "WaysTests") }
        XCTAssertEqual(Ways.load(settings), Ways())
        var ways = silent(for: 900)
        ways.changed(toICloud: true)
        ways.save(settings)
        XCTAssertEqual(Ways.load(settings), ways)
    }

    func testOnlyAnAnswerOfTheMacEndsTheSilence() {
        for kind in ["http-503", "other-version-2", "answer-not-readable"] { XCTAssertTrue(MacError.problem(kind).isAnswer, kind) }
        for kind in ["cannot-connect", "timed-out", "no-network", "icloud-waits"] { XCTAssertFalse(MacError.problem(kind).isAnswer, kind) }
    }
}

/// The whole app over both ways: Tailscale is `FakeMac`, iCloud is `CloudMac`. It uses the real places of the app, as `TakeoverTests` does.
@MainActor
final class BothWaysTests: XCTestCase {
    private let key = TransferKey.new(mac: "mac")
    private var made: MadeUpPages!, mac: CloudMac!, uploader: Uploader!, model: AppModel?, id = ""
    /// The store of the app stays between the tests, so each run has its own page names.
    private let run = String(Int.random(in: 1_000..<1_000_000_000))
    private static let settings = ["Phone.ways", "Phone.iCloudMayNotHelp", "Phone.usesICloud", "Phone.lastAnswer", "Phone.macIsReady", "Phone.wrongKey", "Phone.idDiffers", "madeUpICloud"]
    /// What Tailscale does: nil means that nobody is there.
    nonisolated private static let hello = Locked<(Int, Data)?>(nil)
    nonisolated private static let bundles = Locked(0)

    private func clean() {
        Self.settings.forEach(UserDefaults.standard.removeObject)
        LinkStore.delete(account: "mac")
        try? FileManager.default.removeItem(at: Storage.confirmedPages)
    }

    override func setUp() async throws {
        clean()
        made = try MadeUpPages()
        mac = CloudMac(key)
        try Storage.prepare()
        try LinkStore.save(FakeMac.link)
        let store = PendantIDStore(folder: Storage.library)
        id = try store.saved() ?? store.resolve(vaultIDs: [], connected: UUID().uuidString)
        UserDefaults.standard.set(true, forKey: "Phone.macIsReady")
        UserDefaults.standard.set(true, forKey: "madeUpICloud")
        (Self.hello.value, Self.bundles.value, FakeMac.headers) = (nil, 0, [:])
        FakeMac.answer = { request, body in
            guard let hello = Self.hello.value else { return request.url?.path == "/v1/pages" ? (0, Data()) : (-1, Data()) } // iOS says nothing about uploads
            switch request.url?.path {
            case "/v1/hello": return hello
            case "/v1/pages": Self.bundles.value += 1; return FakeMac.store(body)
            default: return (503, Data())
            }
        }
        let good = answer()
        await mac.set { _, target, body in target == "/v1/hello" ? good : target == "/v1/pages" ? FakeMac.store(body) : (503, Data()) }
    }

    override func tearDown() async throws {
        // The app of this test lives on, and must not talk into the next tests.
        FakeMac.ended(run)
        await model?.endOfTest()
        clean()
        CloudRequests.ask = nil
    }

    private func answer() -> (Int, Data) { (200, try! PhoneLink.encoder.encode(HelloAnswer(pendantID: id, macCollects: false, mac: "mac"))) }

    private func until(_ what: () -> Bool) async { for _ in 0..<400 where !what() { try? await Task.sleep(for: .milliseconds(20)) } }

    @discardableResult
    private func pages(_ range: Range<Int>) throws -> [PendantPageRecord] {
        let ledger = try PendantPageLedger.shared(rootURL: Storage.vault)
        return try range.map { index in
            let page = PendantPageIdentity(deviceID: id, sessionID: "7", runID: run, sequence: index, pageIndex: index)
            _ = try ledger.ingest(MadeUpPage.data(at: .now), for: page)
            return try XCTUnwrap(ledger.record(for: page))
        }
    }

    private func start() async throws -> AppModel {
        let model = AppModel(isUnlocked: { true }, request: LaunchRequest([]), makeUploader: { [weak self, run] journal in
            let new = Uploader(journal: journal, makeSession: { URLSession(configuration: FakeMac.settings(of: run), delegate: $0, delegateQueue: .main) })
            self?.uploader = new
            return new
        })
        model.makeClient = { [run] in $0.isICloud ? MacClient($0) : MacClient($0, session: URLSession(configuration: FakeMac.settings(of: run))) }
        model.makeCloud = { [made, mac, key] only, mark, after in
            CloudPhone(folder: made!.file("cloud"), keys: OneKey(key: key), only: only, mark: mark, after: after) { mac! }
        }
        self.model = model
        model.launched(forBluetooth: true)
        await until { model.ledger != nil }
        return model
    }

    private func silence(isHelping: Bool = false) {
        var ways = Ways()
        ways.answered(mac: "mac")
        ways.wasSilent(at: .now.addingTimeInterval(-1_000))
        ways.changed(toICloud: isHelping)
        ways.save()
    }

    func testICloudTakesOverAndTailscaleComesBack() async throws {
        silence()
        let first = try pages(20_000..<20_100), model = try await start()
        XCTAssertEqual(uploader.link, FakeMac.link)
        await until { self.uploader.bundlesWithIOS > 0 }
        XCTAssertNil(uploader.confirmedHash(first[0].identity))

        await model.askTheMac()
        await until { model.ways.step(isAllowed: true, status: nil) == .openICloud } // the question of the start can still be open
        model.keepTheWay()
        await until { model.usesICloud }
        XCTAssertTrue(model.usesICloud)
        XCTAssertFalse(model.choseICloud, "the switch of the person does not move")
        await until { self.uploader.waiting == 0 }
        XCTAssertEqual(uploader.waiting, 0, "the pages that hung over Tailscale went through iCloud")
        XCTAssertEqual(uploader.confirmedHash(first[99].identity), first[99].rawPageHash)
        XCTAssertEqual(Self.bundles.value, 0)
        let marks = await mac.marks
        XCTAssertEqual(marks, [CloudMark.of(FakeMac.link.key)])

        // Pages are on their way through iCloud when Tailscale comes back.
        await mac.set(isAway: true)
        let second = try pages(20_100..<20_200)
        _ = uploader.add(second)
        uploader.send()
        await until { self.uploader.bundlesWithIOS > 0 }
        Self.hello.value = answer()
        model.lastAskedTailscale = nil
        model.keepTheWay()
        await until { !model.usesICloud && self.uploader.waiting == 0 }
        XCTAssertEqual(uploader.link, FakeMac.link)
        XCTAssertEqual(uploader.waiting, 0)
        XCTAssertGreaterThan(Self.bundles.value, 0)
        XCTAssertEqual(uploader.confirmedHash(second[99].identity), second[99].rawPageHash)
        XCTAssertNil(model.cloud)
        XCTAssertNil(model.ways.silentSince)

        // The Mac took the call before it was cancelled: its late answer, a good and a wrong one, changes nothing.
        let late = PagesAnswer(pages: second.map { PageAnswer(name: $0.key, sha256: $0.rawPageHash) }), wrong = PagesAnswer(pages: second.map { PageAnswer(name: $0.key, sha256: "other") })
        for one in [late, wrong] { uploader.ended(UUID().uuidString, status: 200, body: try PhoneLink.encoder.encode(one), error: nil, usedKey: nil, times: nil) }
        XCTAssertEqual(uploader.waiting, 0)
        XCTAssertEqual(uploader.confirmedHash(second[0].identity), second[0].rawPageHash)
    }

    func testAnotherMacBehindICloudGetsNothing() async throws {
        var ways = Ways()
        ways.answered(mac: "the Mac of the code")
        ways.wasSilent(at: .now.addingTimeInterval(-1_000))
        ways.save()
        // A contact through iCloud says nothing about Tailscale. The app of the test before could write this too, at a bad moment.
        UserDefaults.standard.set(Date.now, forKey: "Phone.lastAnswer")
        try pages(20_200..<20_300)
        let model = try await start()
        await model.askTheMac()
        await until { model.ways.step(isAllowed: true, status: nil) == .openICloud } // the question of the start can still be open
        model.keepTheWay()
        await until { model.cloud?.status == .otherMac }
        XCTAssertEqual(model.cloud?.status, .otherMac)
        XCTAssertFalse(model.usesICloud)
        XCTAssertGreaterThan(uploader.waiting, 0)
        let calls = await mac.calls
        XCTAssertTrue(calls.isEmpty)
    }

    func testAnUploadThatGotThroughOverTailscaleEndsTheSilence() async throws {
        silence()
        let model = try await start()
        await model.askTheMac()
        await until { model.ways.step(isAllowed: true, status: nil) == .openICloud }
        let body = try PhoneLink.encoder.encode(PagesAnswer(pages: []))
        uploader.ended(UploadName(key: UUID().uuidString, group: nil).text, status: 200, body: body, error: nil, usedKey: "Bearer of an old code", times: nil)
        XCTAssertNil(uploader.lastTailscaleAnswer, "an old link code")
        uploader.ended(UploadName(key: UUID().uuidString, group: nil).text, status: 503, body: nil, error: nil, usedKey: "Bearer \(FakeMac.link.key)", times: nil)
        model.keepTheWay()
        XCTAssertNil(model.ways.silentSince)
        XCTAssertNil(model.cloud)
    }

    func testARemovedIPhoneStopsAlsoThroughICloud() async throws {
        silence(isHelping: true)
        await mac.set { _, _, _ in (401, Data()) }
        try pages(20_300..<20_400)
        let model = try await start()
        await until { self.uploader.wrongKey }
        XCTAssertTrue(uploader.wrongKey)
        XCTAssertFalse(model.usesICloud)
        XCTAssertTrue(model.ways.isRefused)
        XCTAssertGreaterThan(uploader.waiting, 0)
        try await Task.sleep(for: .milliseconds(300))
        let before = await mac.calls.count
        uploader.send()
        try await Task.sleep(for: .milliseconds(300))
        let after = await mac.calls.count
        XCTAssertEqual(before, after, "nothing more goes out")
    }

    func testANewStartGoesOnThroughICloudAndTheSwitchEndsIt() async throws {
        silence(isHelping: true)
        let new = try pages(20_400..<20_500), model = try await start()
        XCTAssertTrue(model.usesICloud)
        await until { self.uploader.waiting == 0 }
        XCTAssertEqual(uploader.confirmedHash(new[0].identity), new[0].rawPageHash)
        model.setICloudHelp(false)
        XCTAssertEqual(uploader.link, FakeMac.link)
        XCTAssertNil(model.cloud)
        XCTAssertFalse(Ways.load().isHelping)
    }
}
