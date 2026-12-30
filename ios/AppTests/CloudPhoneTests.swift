import Domain
import XCTest
@testable import Pendant
@testable import PendantKit

/// As `EngineCallback` in the tests of PendantKit: Apple's engine ends the app when a task from its callback asks for a send,
/// a look or a stop, also a plain `Task` that was only started there.
enum EngineCallback {
    @TaskLocal static var isInside = false
    static func check(_ what: String) { if isInside { XCTFail("BUG IN CLIENT OF CLOUDKIT: \(what) from a callback of the engine") } }
}

/// iCloud and the Mac behind it: it answers each call at once, or when `answerAll` is called.
actor CloudMac: CloudLink {
    private let key: TransferKey
    private var handler: (@Sendable (CloudEvent) async -> Bool)?
    private var held: [(name: String, data: Data)] = []
    private(set) var marks: Set<String?> = []
    private(set) var calls: [String] = [], isAway = false, stopped = false, looks = 0
    var answer: @Sendable (String, String, Data) -> (Int, Data) = { _, target, body in target == "/v1/pages" ? FakeMac.store(body) : (500, Data()) }

    init(_ key: TransferKey) { self.key = key }
    func set(isAway: Bool) { self.isAway = isAway }
    func set(_ answer: @escaping @Sendable (String, String, Data) -> (Int, Data)) { self.answer = answer }

    func start(_ handler: @escaping @Sendable (CloudEvent) async -> Bool) { self.handler = handler }
    func stop() {
        EngineCallback.check("a stop")
        stopped = true
    }
    private func tell(_ event: CloudEvent) async { _ = await EngineCallback.$isInside.withValue(true) { await handler?(event) } }
    func account() -> CloudAccount { .ready("person") }
    func owner() -> CloudOwner? { CloudOwner(mac: "mac", key: key.id, madeAt: key.madeAt) }
    func setOwner(_ new: CloudOwner, after before: CloudOwner?) -> CloudOwner { new }
    func remove(_ name: String, from box: CloudBox) { held.removeAll { $0.name == name } }
    func again(_ name: String, from box: CloudBox) {}
    func isThere(_ name: String, in box: CloudBox) -> Bool? { held.contains { $0.name == name } }
    func send() { EngineCallback.check("a send") }
    func fetch() { EngineCallback.check("a fetch") }
    func look() {
        EngineCallback.check("a look")
        looks += 1
    }

    func put(_ name: String, in box: CloudBox, file: URL) {
        guard let data = try? Data(contentsOf: file) else { return }
        held.append((name, data))
        Task {
            await tell(.saved(name: name, landedAt: .now))
            if !isAway { await answerAll() }
        }
    }

    func answerAll() async {
        let all = held
        held = []
        for (name, data) in all {
            guard let (call, body) = try? CloudFrame.decode(CloudCall.self, CloudSeal.open(data, keys: [key], box: .toMac, name: name)) else { continue }
            XCTAssertNil(call.headers["Authorization"], "the key of the link never goes to iCloud")
            calls.append("\(call.method) \(call.target)")
            marks.insert(call.headers[CloudMark.header])
            let (status, content) = answer(call.method, call.target, body), reply = CloudName.reply(call.id, 0)
            guard let sealed = try? CloudSeal.seal(CloudFrame.encode(CloudReply(call: call.id, madeAt: .now, status: status, headers: ["ETag": "\"x\""]), content), with: key, box: .toPhone, name: reply) else { continue }
            await tell(.came(name: reply, data: sealed, landedAt: .now))
        }
    }

    /// As the engine says it, with the same person still there.
    func signOut() async { await tell(.signedOut) }

    func push(_ library: LibrarySnapshot, madeAt: Date) async throws {
        let name = CloudName.library(UUID())
        await tell(.came(name: name, data: try CloudSeal.seal(CloudFrame.encode(CloudReply(madeAt: madeAt), PhoneLink.encoder.encode(library)), with: key, box: .toPhone, name: name), landedAt: .now))
    }
}

private final class LateKey: CloudKeys, @unchecked Sendable {
    let key = Locked<TransferKey?>(nil)
    func keys() -> [TransferKey] { key.value.map { [$0] } ?? [] }
    func add(_ key: TransferKey) {}
}

struct OneKey: CloudKeys {
    let key: TransferKey?
    func keys() -> [TransferKey] { key.map { [$0] } ?? [] }
    func add(_ key: TransferKey) {}
}

@MainActor
final class CloudPhoneTests: XCTestCase {
    private var made: MadeUpPages!
    private let key = TransferKey.new()
    private var mac: CloudMac!
    private var notes: [String] = []
    private var kept: [CloudPhone] = [] // nobody else holds them in a test of the questions

    override func setUp() async throws {
        made = try MadeUpPages()
        mac = CloudMac(key)
        notes = []
    }

    override func tearDown() async throws { (CloudRequests.ask, kept) = (nil, []) }

    private func until(_ what: () -> Bool) async { for _ in 0..<250 where !what() { try? await Task.sleep(for: .milliseconds(20)) } }

    private func phone(hasKey: Bool = true) async throws -> CloudPhone {
        let phone = CloudPhone(folder: made.file("cloud"), keys: OneKey(key: hasKey ? key : nil)) { [mac] in mac! }
        phone.note = { [weak self] in self?.notes.append($0) }
        await phone.start()
        kept.append(phone)
        return phone
    }

    private func uploader(_ pages: [PendantPageRecord], _ phone: CloudPhone) throws -> Uploader {
        let uploader = Uploader(journal: Journal(), bundles: made.file("bundles"), makeSession: { URLSession(configuration: FakeMac.settings, delegate: $0, delegateQueue: .main) })
        (uploader.isAllowed, uploader.macIsReady, uploader.link, uploader.cloud) = (true, true, .iCloud, phone)
        phone.handedOver = { [weak uploader] in uploader?.handedOver() }
        phone.uploaded = { [weak uploader] in uploader?.ended($0, status: $1, body: $2, error: $3, usedKey: nil, times: $4) }
        var queue = try UploadQueue(file: made.file("confirmed"))
        queue.add(pages)
        uploader.start(ledger: made.ledger, queue: queue, newestPage: nil)
        return uploader
    }

    private var client: MacClient { MacClient(.iCloud) }

    /// The stop comes from the callback of the engine, and the look that follows must not.
    func testAStopLooksAgainOutsideTheCallback() async throws {
        let phone = try await phone(), before = await mac.looks
        await mac.signOut()
        for _ in 0..<250 where await mac.looks == before { try await Task.sleep(for: .milliseconds(20)) }
        let after = await mac.looks
        XCTAssertGreaterThan(after, before)
        await until { !phone.status.isProblem }
        XCTAssertFalse(phone.status.isProblem, "the same person is there, so it goes on")
    }

    // MARK: Pages

    func testPagesAreConfirmedOnlyByTheHashOfTheMac() async throws {
        FakeMac.answer = { _, _ in XCTFail("nothing may go over the network"); return (500, Data()) }
        await mac.set(isAway: true)
        let pages = try made.pages(0..<150), phone = try await phone(), uploader = try uploader(pages, phone)
        await until { uploader.bundlesWithIOS == 1 }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(uploader.waiting, 150, "iCloud has them, and that confirms nothing")
        XCTAssertNil(uploader.confirmedHash(pages[0].identity))
        await mac.answerAll()
        await until { uploader.waiting == 0 }
        XCTAssertEqual(uploader.waiting, 0)
        XCTAssertEqual(uploader.confirmedHash(pages[149].identity), pages[149].rawPageHash)
        XCTAssertTrue(notes.contains { $0.hasPrefix("icloud pages status=200 made=") && $0.contains("in-icloud-after=") && $0.contains("mac-after=") && $0.contains("here-after=") }, "\(notes)")
    }

    func testAWrongHashAndAnErrorConfirmNothing() async throws {
        await mac.set { _, _, body in
            let pages = (try? PageBundle.decode(body)) ?? []
            return (200, try! PhoneLink.encoder.encode(PagesAnswer(pages: pages.map { PageAnswer(name: $0.name, sha256: "other") })))
        }
        let pages = try made.pages(0..<100), phone = try await phone(), uploader = try uploader(pages, phone)
        await until { uploader.isPausing }
        XCTAssertEqual(uploader.waiting, 100)
        await mac.set { _, _, _ in (503, Data()) }
        uploader.startAgain()
        await until { uploader.isPausing }
        XCTAssertEqual(uploader.waiting, 100)
    }

    func testANewStartOfTheAppDoesNotSendTheSamePagesAgain() async throws {
        await mac.set(isAway: true)
        let pages = try made.pages(0..<100), before = try await phone(), first = try uploader(pages, before)
        await until { first.bundlesWithIOS == 1 }
        try await Task.sleep(for: .milliseconds(300))
        before.uploaded = { _, _, _, _, _ in } // the old app is gone
        let phone = try await phone(), second = try uploader(pages, phone)
        await until { second.bundlesWithIOS == 1 }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(second.bundlesWithIOS, 1, "the one that is on its way")
        await mac.answerAll()
        await until { second.waiting == 0 }
        XCTAssertEqual(second.waiting, 0)
        let calls = await mac.calls
        XCTAssertEqual(calls.filter { $0.hasSuffix("pages") }.count, 1)
    }

    func testTheOtherWayTakesThePagesThatWaitedInICloud() async throws {
        await mac.set(isAway: true)
        let pages = try made.pages(0..<100), phone = try await phone(), uploader = try uploader(pages, phone)
        await until { uploader.bundlesWithIOS == 1 }
        FakeMac.answer = { _, body in FakeMac.store(body) }
        uploader.link = FakeMac.link
        uploader.startAgain(newKey: true)
        await until { uploader.waiting == 0 }
        XCTAssertEqual(uploader.waiting, 0)
        await phone.close()
        let stopped = await mac.stopped
        XCTAssertTrue(stopped)
    }

    func testWithoutTheKeyThePagesWait() async throws {
        let pages = try made.pages(0..<100), phone = try await phone(hasKey: false), uploader = try uploader(pages, phone)
        await until { uploader.networkProblem != nil }
        XCTAssertEqual(uploader.networkProblem, "icloud-no-key")
        XCTAssertEqual(uploader.waiting, 100)
        XCTAssertEqual(phone.status, .keyIsComing)
        XCTAssertNil(phone.problem, "nothing is wrong yet")
    }

    func testTheLateKeyStartsTheLinkByItself() async throws {
        let keys = LateKey(), phone = CloudPhone(folder: made.file("cloud"), keys: keys) { [mac] in mac! }
        kept.append(phone)
        var starts = 0
        phone.canSendAgain = { starts += 1 }
        await phone.start()
        await phone.look()
        XCTAssertEqual(phone.status, .keyIsComing)
        XCTAssertEqual(starts, 0)
        keys.key.value = key
        await phone.look()
        await phone.look()
        XCTAssertEqual(starts, 1, "one time, and nobody has to press anything")
        await mac.set { _, _, _ in (200, Data("hello".utf8)) }
        XCTAssertEqual(phone.status, .waitsForAnswer)
        _ = try await phone.ask(PhoneLinkCode.iCloud.request(PhoneLinkCode.iCloud.hello), Data(), wait: 3)
        await until { phone.status == .ready }
        XCTAssertEqual(phone.status, .ready)
    }

    func testANewInstallUsesICloudAndACodeKeepsItsWay() {
        XCTAssertTrue(CloudPhone.isFirstWay(choice: nil, hasCode: false, isAvailable: true))
        XCTAssertFalse(CloudPhone.isFirstWay(choice: nil, hasCode: true, isAvailable: true), "Tailscale stays")
        XCTAssertFalse(CloudPhone.isFirstWay(choice: false, hasCode: false, isAvailable: true), "off stays off")
        XCTAssertTrue(CloudPhone.isFirstWay(choice: true, hasCode: true, isAvailable: true))
        XCTAssertFalse(CloudPhone.isFirstWay(choice: true, hasCode: false, isAvailable: false), "a build without the rights")
    }

    func testALargeBacklogGoesInOneBundleAfterTheOther() async throws {
        await mac.set(isAway: true)
        let count = PageBundle.maximumPages * 2 + 100
        let phone = try await phone(), uploader = try uploader(try made.pages(0..<count), phone)
        XCTAssertLessThanOrEqual(uploader.bundlesWithIOS, 1)
        await until { uploader.bundlesWithIOS == 3 }
        XCTAssertEqual(uploader.bundlesWithIOS, 3)
        await until { !phone.isHanding }
        await mac.answerAll()
        await until { uploader.waiting == 0 }
        XCTAssertEqual(uploader.waiting, 0)
    }

    func testWithoutTheICloudPartNothingGoesToTheNetwork() async throws {
        FakeMac.answer = { _, _ in XCTFail("nothing may go over the network"); return (500, Data()) }
        let phone = try await phone(), uploader = try uploader([], phone)
        await until { uploader.maySendLog }
        uploader.cloud = nil
        _ = uploader.add(try made.pages(0..<100))
        try await Task.sleep(for: .milliseconds(200))
        uploader.send()
        await until { uploader.networkProblem != nil }
        XCTAssertEqual(uploader.networkProblem, "icloud-stopped")
        XCTAssertEqual(uploader.waiting, 100)
    }

    func testAnswersWaitUntilTheAppCanUseThem() async throws {
        await mac.set(isAway: true)
        let pages = try made.pages(0..<100), before = try await phone(), first = try uploader(pages, before)
        await until { first.bundlesWithIOS == 1 && !before.isHanding }
        before.uploaded = { _, _, _, _, _ in }
        // A new start of the app: iCloud has the answer, and the list of the pages is not open yet.
        let phone = CloudPhone(folder: made.file("cloud"), keys: OneKey(key: key)) { [mac] in mac! }
        var came = 0
        phone.uploaded = { _, _, _, _, _ in came += 1 }
        await phone.look()
        let looks = await mac.looks
        await mac.answerAll()
        XCTAssertEqual(came, 0)
        await phone.look()
        let after = await mac.looks
        XCTAssertEqual(looks, after, "it does not even look before `start`")
    }

    func testAQuickChangeThereAndBackLeavesNoDeadCalls() async throws {
        await mac.set(isAway: true)
        let first = try await phone()
        _ = try? await first.ask(PhoneLinkCode.iCloud.request(PhoneLinkCode.iCloud.hello), Data(), wait: 0.1)
        let closing = Task { await first.close() }
        let second = CloudPhone(folder: made.file("cloud"), keys: OneKey(key: key), after: closing) { [mac] in mac! }
        kept.append(second)
        await second.start()
        await mac.set { _, _, _ in (200, Data("new".utf8)) }
        await mac.set(isAway: false)
        let answer = try await second.ask(PhoneLinkCode.iCloud.request(PhoneLinkCode.iCloud.hello), Data(), wait: 3)
        XCTAssertEqual(answer.body, .data(Data("new".utf8)))
    }

    // MARK: Questions

    func testAnOldLibraryIsNoAnswerAfterAnEdit() async throws {
        await mac.set(isAway: true)
        await mac.set { method, _, _ in (200, Data(method.utf8)) }
        let phone = try await phone(), link = PhoneLinkCode.iCloud, question = link.request(link.hello)
        _ = try? await phone.ask(question, Data(), wait: 0.1) // the Mac answers it before the edit
        await mac.set(isAway: false)
        await mac.answerAll()
        let edit = try await phone.ask(link.request(link.changes, "POST"), Data("edit".utf8), wait: 3)
        XCTAssertEqual(edit.status, 200)
        _ = try await phone.ask(question, Data(), wait: 3)
        let calls = await mac.calls
        XCTAssertEqual(calls.filter { $0.hasPrefix("GET") }.count, 2, "it was asked again")
    }

    func testTheClientOfTheMacAsksThroughICloud() async throws {
        let hello = HelloAnswer(pendantID: "id", macCollects: false)
        await mac.set { method, target, _ in
            switch target {
            case "/v1/hello": (200, try! PhoneLink.encoder.encode(hello))
            case "/v1/changes": (200, Data("[]".utf8))
            case "/v1/library": (304, Data())
            case let path where path.hasPrefix("/v1/audio/"): (200, Data(repeating: 7, count: 2_500_000))
            default: (404, Data())
            }
        }
        _ = try await phone()
        let answer = try await client.hello()
        XCTAssertEqual(answer.pendantID, "id")
        let changes = try await client.send([])
        XCTAssertEqual(changes.count, 0)
        let library = try await client.library(revision: "\"x\"")
        XCTAssertNil(library)
        let states = try await client.recordingStates()
        XCTAssertNil(states)
        let downloaded = try await client.audio(UUID()), file = try XCTUnwrap(downloaded)
        XCTAssertEqual(try Data(contentsOf: file), Data(repeating: 7, count: 2_500_000))
    }

    func testALateAnswerIsKeptForTheNextSameQuestion() async throws {
        await mac.set(isAway: true)
        await mac.set { _, _, _ in (200, Data("first".utf8)) }
        let phone = try await phone(), request = PhoneLinkCode.iCloud.request(PhoneLinkCode.iCloud.hello)
        for _ in 0..<2 { // the second one joins the first one
            do {
                _ = try await phone.ask(request, Data(), wait: 0.2)
                XCTFail("the Mac is away")
            } catch { XCTAssertEqual(ErrorKind.name(error), "icloud-waits") }
        }
        await mac.answerAll()
        let calls = await mac.calls
        XCTAssertEqual(calls, ["GET /v1/hello"])
        let answer = try await phone.ask(request, Data(), wait: 0.2)
        XCTAssertEqual(answer.body, .data(Data("first".utf8)))
        do {
            _ = try await phone.ask(request, Data(), wait: 0.2)
            XCTFail("an answer is used one time")
        } catch {}
    }

    func testAMissingKeyHasItsOwnText() async throws {
        _ = try await phone(hasKey: false)
        do {
            _ = try await client.hello()
            XCTFail("no key")
        } catch {
            XCTAssertEqual(error as? MacError, .problem("icloud-no-key"))
            XCTAssertNotEqual((error as? MacError)?.text, MacError.problem("other").text)
        }
    }

    // MARK: The library

    func testTheLibraryThatComesByItself() async throws {
        let store = LibraryStore(), folder = made.file("notes")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { UserDefaults.standard.removeObject(forKey: LibraryStore.dateKey) }
        UserDefaults.standard.removeObject(forKey: LibraryStore.dateKey)
        store.open(folder: folder)
        let phone = try await phone()
        phone.libraryCame = { await store.libraryCame($0, madeAt: $1) }
        let new = Date.now.addingTimeInterval(60)
        try await mac.push(LibrarySnapshot(revision: "b", recordings: [], importedPages: ["1/2": 5]), madeAt: new)
        await until { store.hasLibrary }
        XCTAssertEqual(store.importedPages, ["1/2": 5])
        try await mac.push(LibrarySnapshot(revision: "a", recordings: [], importedPages: [:]), madeAt: new.addingTimeInterval(-30))
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(store.importedPages, ["1/2": 5], "an older one never takes the place of a newer one")
    }

    /// 30 December 2026: a question waited, so the library that came was thrown away, and iCloud did not have it any more.
    func testALibraryThatComesDuringAQuestionIsUsed() async throws {
        let store = LibraryStore(), folder = made.file("notes")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { UserDefaults.standard.removeObject(forKey: LibraryStore.dateKey) }
        UserDefaults.standard.removeObject(forKey: LibraryStore.dateKey)
        store.open(folder: folder)
        await mac.set(isAway: true)
        let phone = try await phone()
        phone.libraryCame = { await store.libraryCame($0, madeAt: $1) }
        store.link = .iCloud
        store.refresh()
        for _ in 0..<250 where phone.isHanding || !store.isRefreshing { try await Task.sleep(for: .milliseconds(20)) }
        try await mac.push(LibrarySnapshot(revision: "b", recordings: [], importedPages: ["1/2": 5]), madeAt: .now)
        await until { store.hasLibrary }
        XCTAssertTrue(store.isRefreshing, "the question still waits")
        XCTAssertEqual(store.importedPages, ["1/2": 5])
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent(LibraryStore.libraryFile).path))
        await phone.close()
        await until { !store.isRefreshing }
    }

    /// One page said "Connected with your Mac." and "The Mac did not answer".
    func testTheStatusAndTheProblemSayTheSame() async throws {
        await mac.set { _, _, _ in (200, Data("hello".utf8)) }
        let phone = try await phone(), link = PhoneLinkCode.iCloud
        _ = try await phone.ask(link.request(link.hello), Data(), wait: 3)
        await until { phone.status == .ready }
        await mac.set(isAway: true)
        do {
            _ = try await phone.ask(link.request(link.library), Data(), wait: 0.2)
            XCTFail("the Mac is away")
        } catch { XCTAssertEqual(ErrorKind.name(error), "icloud-waits") }
        XCTAssertEqual(phone.status, .macIsSilent)
        XCTAssertNil(phone.problem, "nothing for the person to do")
        var again = 0
        phone.canSendAgain = { again += 1 }
        await mac.answerAll()
        await until { phone.status == .ready }
        XCTAssertEqual(phone.status, .ready)
        XCTAssertEqual(again, 1, "the same question gets the late answer")
    }

    func testTheICloudWayIsNoLinkCode() {
        XCTAssertNil(PhoneLinkCode(PhoneLinkCode.iCloud.text))
        XCTAssertFalse(FakeMac.link.isICloud)
    }
}
