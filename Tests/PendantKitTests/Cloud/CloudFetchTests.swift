import Domain
import Foundation
import XCTest
@testable import PendantKit

/// A look asks iCloud itself. Apple's engine asks only after a push, and a push can be late or missing (30 December 2026).
final class CloudFetchTests: XCTestCase {
    func testALookGetsWhatWaitsWithoutAPush() async throws {
        let world = try await World()
        await world.macLink.set { $0.noPush = true }
        await world.phoneLink.set { $0.noPush = true }
        try await world.sendBundle(1)
        await world.phoneLink.sync()
        await world.macLink.sync()
        await world.mac.idle()
        XCTAssertEqual(world.bundles.value, 0, "without a push, the engine brings nothing")
        await world.mac.look()
        await world.mac.idle()
        XCTAssertEqual(world.bundles.value, 1)
        await world.macLink.sync()
        await world.phone.look()
        await world.phone.idle()
        XCTAssertEqual(world.answers.count, 1)
    }

    // MARK: The same message two times

    /// The engine got the call before it was deleted, and gives it to the desk after the answer.
    func testACallThatWasAnsweredIsNotDoneAgain() async throws {
        let world = try await World()
        try await world.sendBundle(1)
        await world.phoneLink.sync()
        let name = await world.cloud.names(.toMac)[0], found = await world.cloud.get(name, .toMac), call = try XCTUnwrap(found)
        await world.macLink.sync()
        await world.mac.idle()
        await world.macLink.sync() // iCloud has the answer
        await world.mac.idle()
        await world.mac.handle(.came(name: name, data: call.0, landedAt: call.1))
        await world.mac.idle()
        XCTAssertEqual(world.bundles.value, 1, "while its deletion waits")
        await world.run()
        await world.mac.handle(.came(name: name, data: call.0, landedAt: call.1))
        await world.run()
        XCTAssertEqual(world.bundles.value, 1, "after its deletion")
        XCTAssertEqual(world.answers.count, 1)
        let isEmpty = await world.cloud.isEmpty
        XCTAssertTrue(isEmpty)
    }

    func testAnAnswerThatComesTwoTimesAtOnceIsGivenOneTime() async throws {
        let world = try await World()
        try await world.sendBundle(1)
        await world.runUntilTheAnswersWait()
        let name = await world.cloud.names(.toPhone)[0], found = await world.cloud.get(name, .toPhone), answer = try XCTUnwrap(found)
        await comesTwoTimesAtOnce(name, answer.0, world)
        XCTAssertEqual(world.answers.count, 1)
    }

    func testALibraryThatComesTwoTimesAtOnceIsGivenOneTime() async throws {
        let world = try await World()
        try await world.sendBundle(1)
        await world.run()
        await world.mac.sendLibrary { _ in LibrarySnapshot(revision: "a", recordings: [], importedPages: [:]) }
        await world.macLink.sync()
        let name = await world.cloud.names(.toPhone)[0], found = await world.cloud.get(name, .toPhone), library = try XCTUnwrap(found)
        await comesTwoTimesAtOnce(name, library.0, world)
        XCTAssertEqual(world.libraries.count, 1)
    }

    private func comesTwoTimesAtOnce(_ name: String, _ data: Data, _ world: World) async {
        world.phoneIsBusy.value = true
        let phone = world.phone!, before = world.delivered.value.count
        let first = Task { await phone.handle(.came(name: name, data: data, landedAt: nil)) }
        for _ in 0..<500 where world.delivered.value.count == before { try? await Task.sleep(for: .milliseconds(2)) }
        let second = Task { await phone.handle(.came(name: name, data: data, landedAt: nil)) }
        try? await Task.sleep(for: .milliseconds(100))
        world.phoneIsBusy.value = false
        await first.value
        await second.value
    }

    // MARK: The token

    private actor Server: CloudServer {
        private var isOver = false
        func end() { isOver = true }
        private let pages: [(after: String?, result: Result<CloudPage, CloudFetchProblem>)], messages: [String: Data]
        private(set) var asked: [String?] = []
        init(_ pages: [(after: String?, result: Result<CloudPage, CloudFetchProblem>)], messages: [String: Data] = [:]) { (self.pages, self.messages) = (pages, messages) }
        func changes(after token: Data?) throws -> CloudPage {
            let token = token.map { String(decoding: $0, as: UTF8.self) }
            asked.append(token)
            guard !isOver, let page = pages.first(where: { $0.after == token }) else { return CloudPage(items: [], token: Data((token ?? "end").utf8)) }
            return try page.result.get()
        }
        func message(_ name: String) -> CloudEvent? { messages[name].map { .came(name: name, data: $0, landedAt: nil) } }
    }

    private static func page(_ names: [String], _ token: String, more: Bool = false) -> Result<CloudPage, CloudFetchProblem> {
        .success(CloudPage(items: names.map { $0.hasPrefix("large") ? .large($0) : .event(.came(name: $0, data: Data(), landedAt: nil)) }, token: Data(token.utf8), hasMore: more))
    }

    private let now = Shared(Date(timeIntervalSince1970: 1_800_000_000)), told = Shared<[String]>([]), takes = Shared(Int.max)
    private let file = FileManager.default.temporaryDirectory.appendingPathComponent("token-\(UUID().uuidString).json")

    override func tearDown() { try? FileManager.default.removeItem(at: file) }

    /// Without `fetch`, each one is a new start of the app.
    private func run(_ server: Server, person: String = "a", with fetch: CloudFetch? = nil) async {
        await (fetch ?? CloudFetch(file: file) { [now] in now.value }).run(for: person, at: server) { [told, takes] event in
            guard takes.value > 0 else { return false }
            takes.change { $0 -= 1 }
            switch event {
            case .came(let name, _, _): told.change { $0.append(name) }
            case .cleared: told.change { $0.append("cleared") }
            case .note(let text): told.change { $0.append(text) }
            default: break
            }
            return true
        }
    }

    func testAllPagesComeAndTheTokenIsKept() async {
        let server = Server([(nil, Self.page(["a", "large"], "1", more: true)), ("1", Self.page(["b", "large-gone"], "2"))], messages: ["large": Data()])
        await run(server)
        XCTAssertEqual(told.value, ["a", "large", "b"])
        await run(server)
        let asked = await server.asked
        XCTAssertEqual(asked, [nil, "1", "2"])
    }

    func testTheTokenIsSavedOnlyAfterTheDeskHasTheMessages() async {
        let server = Server([(nil, Self.page(["a", "b"], "1", more: true)), ("1", Self.page(["c"], "2"))])
        takes.value = 1
        await run(server) // the link stops between two messages
        takes.value = .max
        await run(server)
        XCTAssertEqual(told.value, ["a", "a", "b", "c"], "b was never taken, so all of its page comes again")
    }

    func testAStopMeanwhileSavesNothing() async {
        let server = Server([(nil, Self.page(["a"], "1"))]), fetch = CloudFetch(file: file)
        await fetch.run(for: "a", at: server) { _ in
            await fetch.stop()
            return true
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testAnExpiredTokenAndAnotherAccountBeginFromTheStart() async {
        await run(Server([(nil, Self.page(["a"], "1"))]))
        let server = Server([("1", .failure(.oldToken)), (nil, Self.page(["a", "b"], "2"))])
        await run(server)
        XCTAssertEqual(told.value, ["a", "a", "b"])
        await run(server, person: "b")
        let asked = await server.asked
        XCTAssertEqual(asked, ["1", nil, nil])
    }

    func testDeletedData() async {
        let deleted = Server([(nil, .failure(.deleted)), ("1", .failure(.deleted))])
        await run(deleted)
        XCTAssertEqual(told.value, [], "this device never used it")
        await run(Server([(nil, Self.page([], "1"))]))
        await run(deleted)
        XCTAssertEqual(told.value, ["cleared"])
        await run(deleted)
        XCTAssertEqual(told.value, ["cleared"], "it is said one time")
    }

    func testABoxThatIsNotThereIsNoProblem() async {
        await run(Server([(nil, Self.page([], "1"))]))
        await run(Server([("1", .failure(.noBox))]))
        await run(Server([(nil, Self.page(["a"], "1"))]))
        XCTAssertEqual(told.value, ["a"], "the new box is read from its start")
    }

    func testAPauseThatICloudAsksForAndOneLineForEachProblem() async {
        let fetch = CloudFetch(file: file) { [now] in now.value }
        let busy = Server([(nil, .failure(.later(100)))])
        await run(busy, with: fetch)
        now.change { $0 += 99 }
        await run(busy, with: fetch)
        var asked = await busy.asked.count
        XCTAssertEqual(asked, 1)
        now.change { $0 += 1 }
        await run(busy, with: fetch)
        asked = await busy.asked.count
        XCTAssertEqual(asked, 2)
        XCTAssertEqual(told.value, ["look: iCloud asks for a pause"])
        now.change { $0 += 100 }
        let away = Server([(nil, .failure(.other("no network")))])
        for _ in 0..<3 { await run(away, with: fetch) }
        XCTAssertEqual(told.value.count, 2)
    }

    // MARK: The clock of the Mac

    func testTheMacAsksOftenWhileTheIPhoneIsThere() {
        let now = now.value
        let pauses = [5, 599, 600, 86_400, CloudLimits.silence].map { CloudMacDesk.pause(lastCall: now.addingTimeInterval(-$0), at: now) }
        XCTAssertEqual(pauses, [20, 20, 60, 60, 300])
        XCTAssertEqual(CloudMacDesk.pause(lastCall: nil, at: now), 300, "no iPhone was ever here")
    }

    func testTheShortQuestionOfTheMacIsEnough() async throws {
        let world = try await World()
        await world.macLink.set { $0.noPush = true }
        try await world.sendBundle(1)
        await world.phoneLink.sync()
        await world.mac.fetch()
        await world.mac.idle()
        XCTAssertEqual(world.bundles.value, 1)
        await world.mac.handle(.cleared("deleted"))
        try await world.sendBundle(2)
        await world.phoneLink.sync()
        await world.mac.fetch()
        await world.mac.idle()
        XCTAssertEqual(world.bundles.value, 1, "a link that stopped takes nothing")
    }

    /// Notes of the version before this one must stay readable: with empty ones, the Mac would forget its own name.
    func testTheNotesOfAnOlderVersion() throws {
        let old = #"{"calls":{},"sent":{},"removing":[],"missing":[],"mac":"m"}"#
        XCTAssertEqual(try PhoneLink.decoder.decode(CloudMacDesk.State.self, from: Data(old.utf8)).mac, "m")
    }

    // MARK: What the iPhone says

    /// "Connected" and "did not answer" may not be on one page.
    func testAQuestionWithoutAnAnswerChangesTheStatus() async throws {
        let world = try await World()
        try await world.phone.send("first", "GET", "/v1/hello")
        await world.run()
        var status = await world.phone.status
        XCTAssertEqual(status, .ready)
        try await world.phone.send("question", "GET", "/v1/hello")
        status = await world.phone.status
        XCTAssertEqual(status, .ready, "a normal wait")
        await world.phone.nobodyWaits(for: "question")
        status = await world.phone.status
        XCTAssertEqual(status, .macIsSilent)
        XCTAssertTrue(status.canSend)
        XCTAssertFalse(status.isProblem)
        await world.run()
        status = await world.phone.status
        XCTAssertEqual(status, .ready, "the late answer came")
    }

    // MARK: Found by the review

    /// The disk is full: the notes of the desk are not saved, and the app ends then.
    func testAMessageThatTheDeskCouldNotKeepComesAgain() async throws {
        let world = try await World()
        try await world.sendBundle(1)
        await world.phoneLink.sync()
        await world.macLink.set { $0.noPush = true }
        world.pagesWait.value = true
        let notes = world.root.appendingPathComponent("cloud-mac/state.json"), away = world.root.appendingPathComponent("state-away")
        try FileManager.default.moveItem(at: notes, to: away)
        try FileManager.default.createDirectory(at: notes.appendingPathComponent("x"), withIntermediateDirectories: true)
        await world.mac.fetch()
        // Only what is on the disk now is there after the end of the app.
        let old = world.mac!
        try await Task.sleep(for: .milliseconds(20))
        try FileManager.default.removeItem(at: notes)
        try FileManager.default.moveItem(at: away, to: notes)
        try await world.startMac()
        await world.mac.look()
        let calls = await world.mac.state.calls.count
        XCTAssertEqual(calls, 1)
        world.pagesWait.value = false
        await old.idle()
        await world.mac.idle()
    }

    /// Each try gets the whole file again, so it may not go with the clock of the short questions.
    func testAFileThatDoesNotComeIsNotAskedForAtEachQuestion() async throws {
        let world = try await World()
        await world.macLink.set { ($0.withoutFile, $0.noPush) = (true, true) }
        try await world.sendBundle(1)
        await world.phoneLink.sync()
        for _ in 0..<90 { // half an hour
            await world.mac.fetch()
            world.wait(20)
        }
        let agains = await world.macLink.askedAgain
        XCTAssertGreaterThan(agains, 2)
        XCTAssertLessThan(agains, 10)
        await world.macLink.set { $0.withoutFile = false }
        await world.mac.look()
        await world.run()
        XCTAssertEqual(world.answers.count, 1)
    }

    func testAfterAProblemTheNextQuestionWaits() async {
        let fetch = CloudFetch(file: file) { [now] in now.value }, server = Server([(nil, Self.page(["a"], "1"))])
        takes.value = 0 // nothing can be kept
        await run(server, with: fetch)
        await run(server, with: fetch)
        var asked = await server.asked.count
        XCTAssertEqual(asked, 1)
        now.change { $0 += CloudFetch.pauseAfterAProblem }
        takes.value = .max
        await run(server, with: fetch)
        asked = await server.asked.count
        XCTAssertEqual(asked, 2)
        XCTAssertEqual(told.value, ["a"])
    }

    func testATokenThatIsRefusedAgainAndAgainEnds() async {
        let server = Server([(nil, Self.page(["a"], "1", more: true)), ("1", .failure(.oldToken))])
        let work = Task { await run(server) }
        try? await Task.sleep(for: .milliseconds(200))
        work.cancel()
        let asked = await server.asked.count
        XCTAssertLessThan(asked, 6)
        await server.end()
        await work.value
    }

    func testTurningItOffAlsoRemovesWhatDidNotCome() async throws {
        let world = try await World()
        await world.macLink.set { $0.withoutFile = true }
        try await world.sendBundle(1)
        await world.phoneLink.sync()
        await world.macLink.sync()
        await world.mac.removeAll()
        await world.macLink.sync()
        let isEmpty = await world.cloud.isEmpty
        XCTAssertTrue(isEmpty)
    }

    func testANewerAnswerEndsTheSilence() async throws {
        let world = try await World()
        try await world.phone.send("old", "GET", "/v1/hello")
        await world.phoneLink.sync()
        await world.phone.nobodyWaits(for: "old")
        world.pagesWait.value = false
        let name = await world.cloud.names(.toMac)[0]
        await world.cloud.remove(name, .toMac) // it was lost
        world.wait(10)
        try await world.phone.send("new", "GET", "/v1/hello")
        await world.run()
        XCTAssertEqual(world.answers.map(\.name), ["new"])
        let status = await world.phone.status
        XCTAssertEqual(status, .ready)
    }

    func testThePauseForMissingMessages() {
        var pause = MissingPause(), at = now.value, asked: [Int] = []
        for second in stride(from: 0, through: 3_600, by: 20) where pause.isOver(at: at.addingTimeInterval(Double(second)), isEmpty: false) { asked.append(second) }
        XCTAssertEqual(asked, [0, 60, 180, 420, 900, 1_800, 2_700, 3_600])
        at += 3_620
        XCTAssertFalse(pause.isOver(at: at, isEmpty: true))
        XCTAssertTrue(pause.isOver(at: at, isEmpty: false), "another message does not wait for the first one")
    }

    func testAClockThatIsSetBackEndsThePause() async {
        let fetch = CloudFetch(file: file) { [now] in now.value }, server = Server([(nil, .failure(.later(100)))])
        await run(server, with: fetch)
        now.change { $0 -= 86_400 }
        await run(server, with: fetch)
        let asked = await server.asked.count
        XCTAssertEqual(asked, 2)
    }

    func testTheClockOfTheMacWasSetBack() {
        XCTAssertEqual(CloudMacDesk.pause(lastCall: now.value.addingTimeInterval(CloudLimits.silence), at: now.value), 300)
    }
}
