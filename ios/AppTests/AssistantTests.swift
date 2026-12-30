import Domain
import Foundation
import Synchronization
import XCTest
@testable import Pendant
@testable import PendantKit

@MainActor
final class AssistantTests: XCTestCase {
    private final class Ear: AssistantEar {
        var output: AsyncThrowingStream<String, any Error>.Continuation?
        var hasSound = true, staysOpen = false
        var starts = 0, stops = 0, last: String?, refuses: AssistantEarProblem?, headset: String?
        var isHeadset = false
        func hear(headset: String?) async throws -> AsyncThrowingStream<String, any Error> {
            starts += 1
            self.headset = headset
            if let refuses { throw refuses }
            let (words, output) = AsyncThrowingStream.makeStream(of: String.self)
            self.output = output
            if hasSound { output.yield("") }
            return words
        }
        func stop() {
            guard let output else { return }
            stops += 1
            if let last { output.yield(last) }
            if !staysOpen { output.finish() }
            if !staysOpen { self.output = nil }
        }
    }

    private final class Mouth: AssistantMouth {
        var ended: () -> Void = {}
        var isSpeaking = false, said: [String] = []
        var voices: [String: String] = [:]
        func say(_ sentence: String, voice: String?) { (isSpeaking, said) = (true, said + [sentence]) }
        func finish() {}
        var left: [Bool] = []
        func stop(leavesSound: Bool) {
            guard isSpeaking else { return }
            left.append(leavesSound)
            isSpeaking = false
            ended()
        }
    }

    /// Answers with these events. Without a list, it waits until it is cancelled.
    private final class Service: AssistantService {
        private let state = Mutex<(answers: [[AssistantEvent]], problem: AssistantProblem?, requests: [AssistantRequest])>(([], nil, []))
        var requests: [AssistantRequest] { state.withLock { $0.requests } }
        func will(_ answers: [AssistantEvent]..., problem: AssistantProblem? = nil) { state.withLock { ($0.answers, $0.problem) = (answers, problem) } }
        private let open = Mutex<AsyncThrowingStream<AssistantEvent, any Error>.Continuation?>(nil)
        func more(_ event: AssistantEvent) { open.withLock { _ = $0?.yield(event) } }
        func answer(_ request: AssistantRequest) -> AsyncThrowingStream<AssistantEvent, any Error> {
            let (events, problem) = state.withLock { state -> ([AssistantEvent]?, AssistantProblem?) in
                state.requests.append(request)
                return (state.answers.isEmpty ? nil : state.answers.removeFirst(), state.problem)
            }
            return AsyncThrowingStream { output in
                open.withLock { $0 = output }
                events?.forEach { output.yield($0) }
                if let problem { output.finish(throwing: problem) } else if events != nil { output.finish() }
            }
        }
    }

    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("assistant-\(UUID().uuidString)", isDirectory: true)
    private let defaults = UserDefaults(suiteName: "AssistantTests")!
    private let ear = Ear(), mouth = Mouth(), service = Service()
    private var clock = Date(timeIntervalSince1970: 1_800_000_000)
    private var taken: String?
    private var log: [String] = []
    private var keys = MadeUpAssistant.keys([.claude: Data("sk-ant-secret".utf8)])
    private let tea: [AssistantEvent] = [.text("Green tea is good. "), .text("It has caffeine."), .ended(.answer, calls: [], replay: ["green"])]

    func testAStartFromOutsideWaitsForTheScreenButNotLong() async throws {
        let assistant = make()
        assistant.askFromOutside(at: clock)
        XCTAssertEqual(ear.starts, 0)
        assistant.activeChanged(true)
        await until { self.ear.starts == 1 }
        assistant.askFromOutside(at: clock) // it listens already
        XCTAssertEqual(ear.starts, 1)
        assistant.activeChanged(false)
        await until { !assistant.isBusy }
        assistant.askFromOutside(at: clock)
        clock += 60
        assistant.activeChanged(true)
        assistant.askFromOutside(at: clock + 100) // the clock was changed
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(ear.starts, 1)
    }

    func testAStartFromOutsideKeepsAllRules() async throws {
        // First the one without the yes: a yes stays in the settings.
        let new = make(agreed: false)
        new.activeChanged(true)
        new.askFromOutside(at: clock)
        XCTAssertEqual(new.trouble, .notAgreed)
        taken = "A personal note is recording."
        let assistant = make()
        assistant.activeChanged(true)
        assistant.askFromOutside(at: clock)
        XCTAssertEqual(assistant.trouble, .text("A personal note is recording."))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(ear.starts, 0)
        XCTAssertEqual(service.requests.count, 0)
    }

    func testEachStartIsTakenOneTime() {
        let start = AssistantStart()
        XCTAssertNil(start.take())
        start.ask(at: clock)
        XCTAssertEqual(start.take(), clock)
        XCTAssertNil(start.take())
    }

    override func setUp() async throws { defaults.removePersistentDomain(forName: "AssistantTests") }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    private func make(agreed: Bool = true) -> Assistant {
        let assistant = Assistant(ear: ear, mouth: mouth, keys: keys, store: AssistantStore(folder: folder), defaults: defaults, askPermission: { true }, now: { self.clock }, service: { _ in self.service })
        assistant.settings.provider = .claude
        if agreed { assistant.agree(to: .claude) }
        assistant.microphoneIsTaken = { self.taken }
        assistant.note = { self.log.append($0) }
        assistant.start()
        return assistant
    }
    private func until(_ what: () -> Bool, line: UInt = #line) async {
        for _ in 0..<250 where !what() { try? await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(what(), "it did not come", line: line)
    }
    private func type(_ text: String, _ assistant: Assistant) async {
        assistant.draft = text
        assistant.sendDraft()
        await until { !assistant.isBusy }
    }

    func testATypedQuestionGetsAnAnswerAsTextOnly() async throws {
        let assistant = make()
        service.will(tea)
        await type("Which tea?", assistant)
        let turn = try XCTUnwrap(assistant.session?.turns.first)
        XCTAssertEqual([turn.question, turn.answer], ["Which tea?", "Green tea is good. It has caffeine."])
        XCTAssertNil(turn.problem)
        XCTAssertNotNil(turn.ended)
        XCTAssertTrue(mouth.said.isEmpty) // nobody spoke
        XCTAssertEqual(AssistantStore(folder: folder).all(), assistant.sessions)
        XCTAssertEqual(assistant.draft, "")
    }

    func testNothingGoesOutBeforeThePersonAgreed() async {
        let assistant = make(agreed: false)
        assistant.draft = "Which tea?"
        assistant.sendDraft()
        XCTAssertEqual(assistant.trouble, .notAgreed)
        XCTAssertEqual(assistant.draft, "Which tea?")
        assistant.press()
        XCTAssertEqual(ear.starts, 0)
        XCTAssertTrue(service.requests.isEmpty)
    }

    func testWithoutAKeyNothingBegins() {
        keys = MadeUpAssistant.keys()
        let assistant = make()
        assistant.press()
        XCTAssertEqual(assistant.trouble, .notConnected)
        XCTAssertEqual(ear.starts, 0)
    }

    func testASpokenQuestionEndsWithTheSecondTapAndTakesTheLastWords() async throws {
        let assistant = make()
        var turns: [Bool] = []
        assistant.turned = { turns.append(assistant.isHearing) }
        assistant.headset = { "glasses" }
        service.will(tea)
        assistant.press()
        await until { assistant.state == .listening }
        ear.output?.yield("Which")
        await until { assistant.heard == "Which" }
        ear.last = "Which tea?"
        assistant.press()
        XCTAssertEqual(ear.stops, 1) // the microphone is off at once
        await until { !assistant.isBusy }
        XCTAssertEqual(assistant.session?.turns.map(\.question), ["Which tea?"])
        XCTAssertEqual(assistant.session?.turns.first?.start, .spoken)
        XCTAssertEqual(turns, [true, false]) // the drafts wait for the question
        XCTAssertEqual(ear.headset, "glasses")
    }

    func testAQuestionEndsAfterASilence() async {
        let assistant = make()
        service.will(tea)
        assistant.press()
        await until { assistant.state == .listening }
        ear.output?.yield("Which tea?")
        await until { assistant.session?.turns.first?.ended != nil }
        XCTAssertEqual(assistant.session?.turns.first?.question, "Which tea?")
    }

    func testTheLockKeepsTheWordsAndSendsNothing() async {
        let assistant = make()
        assistant.press()
        await until { assistant.state == .listening }
        ear.output?.yield("My secret")
        await until { assistant.heard == "My secret" }
        assistant.activeChanged(false)
        XCTAssertEqual(ear.stops, 1)
        await until { !assistant.isHearing }
        XCTAssertEqual(assistant.draft, "My secret")
        XCTAssertTrue(service.requests.isEmpty)
    }

    func testTheLockAfterTheSecondTapSendsNothing() async {
        let assistant = make()
        assistant.press()
        await until { assistant.state == .listening }
        ear.output?.yield("My secret")
        await until { assistant.heard == "My secret" }
        assistant.press()
        assistant.activeChanged(false)
        await until { !assistant.isHearing }
        XCTAssertEqual(assistant.draft, "My secret")
        XCTAssertTrue(service.requests.isEmpty)
    }

    func testAPersonalNoteStopsTheQuestionFirst() async {
        let assistant = make()
        assistant.press()
        await until { assistant.state == .listening }
        assistant.makeWay()
        XCTAssertNil(ear.output) // before the note takes the microphone
        await until { !assistant.isBusy }
        taken = "A personal note is running."
        assistant.press()
        XCTAssertEqual(assistant.trouble, .text("A personal note is running."))
        XCTAssertEqual(ear.starts, 1)
        service.will(tea)
        await type("Which tea?", assistant)
        XCTAssertEqual(assistant.session?.turns.first?.answer.isEmpty, false)
        XCTAssertTrue(mouth.said.isEmpty) // text only
    }

    func testThePersonSpeaksOnlyWhenTheRightMicrophoneHasSound() async {
        ear.hasSound = false // the glasses change their connection
        let assistant = make()
        assistant.press()
        await until { ear.output != nil }
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(assistant.state, .starting)
        ear.output?.yield("")
        await until { assistant.state == .listening }
        assistant.makeWay()
    }

    func testTheEngineIsQuietOnlyAfterItsLastWords() async {
        let assistant = make()
        assistant.press()
        await until { assistant.state == .listening }
        ear.staysOpen = true
        assistant.makeWay()
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(assistant.isHearing) // the live text must wait for it
        ear.output?.yield("Which tea")
        ear.output?.finish()
        await assistant.quiet()
        XCTAssertFalse(assistant.isHearing)
        XCTAssertEqual(assistant.draft, "Which tea")
        XCTAssertTrue(service.requests.isEmpty)
    }

    func testARecordingThatThePersonPlaysGoesBeforeTheVoice() async {
        let assistant = make()
        ear.isHeadset = true
        assistant.press()
        await until { assistant.state == .listening }
        ear.output?.yield("One")
        await until { assistant.heard == "One" }
        assistant.press()
        await until { service.requests.count == 1 }
        service.more(.text("<spoken>Green tea is good. It"))
        await until { mouth.said.count == 1 }
        assistant.playerBegan()
        XCTAssertEqual(mouth.left, [true]) // the player has the sound
        service.more(.text(" has caffeine. Drink it.</spoken>"))
        await until { assistant.session?.turns.first?.answer.hasSuffix("Drink it.") == true }
        XCTAssertEqual(mouth.said.count, 1)
        assistant.stopAnswer()
        await until { !assistant.isBusy }
        service.will(both)
        await hear("Two", assistant)
        XCTAssertEqual(mouth.said.count, 2) // the next answer speaks again
    }

    func testTakingTheYesBackStopsTheAnswer() async {
        let assistant = make()
        assistant.draft = "One"
        assistant.sendDraft()
        await until { service.requests.count == 1 }
        assistant.agree(to: .claude, false)
        await until { !assistant.isBusy }
        XCTAssertEqual(service.requests.count, 1)
        XCTAssertEqual(assistant.session?.turns.first?.problem, "stopped")
    }

    func testACallDuringTheQuestionSendsNothing() async {
        let assistant = make()
        assistant.press()
        await until { assistant.state == .listening }
        ear.output?.yield("Which tea")
        ear.output?.finish(throwing: AssistantEarProblem.interrupted)
        await until { !assistant.isHearing }
        XCTAssertEqual(assistant.draft, "Which tea")
        XCTAssertNotNil(assistant.trouble)
        XCTAssertTrue(service.requests.isEmpty)
    }

    func testASecondQuestionGoesOnWithTheSessionAndALaterOneDoesNot() async throws {
        let assistant = make()
        service.will(tea, tea, tea)
        await type("One", assistant)
        clock += 60
        await type("Two", assistant)
        XCTAssertEqual(assistant.session?.turns.map(\.question), ["One", "Two"])
        XCTAssertEqual(service.requests[1].items.count, 3)
        XCTAssertEqual(service.requests[1].items[1], .replay(["green"]))
        XCTAssertEqual(service.requests[0].instructions, service.requests[1].instructions)
        let first = try XCTUnwrap(assistant.session?.id)
        XCTAssertFalse(assistant.store.isClosed(first))
        clock += Assistant.pause
        await type("Three", assistant)
        XCTAssertTrue(assistant.store.isClosed(first))
        XCTAssertEqual(service.requests[2].items.count, 1)
        XCTAssertEqual(assistant.sessions.count, 2)
    }

    func testAProblemKeepsTheQuestionAndLeavesTheHistoryClean() async {
        let assistant = make()
        service.will([.text("Green")], problem: .noInternet)
        await type("One", assistant)
        XCTAssertEqual(assistant.session?.turns.first?.answer, "Green")
        XCTAssertEqual(assistant.session?.turns.first?.problem, "no-internet")
        XCTAssertEqual(assistant.trouble, .text("No internet. Your question is saved."))
        XCTAssertEqual(service.requests.count, 1) // never again by itself
        service.will(tea)
        assistant.askAgain(assistant.session!.turns[0])
        await until { !assistant.isBusy }
        XCTAssertEqual(service.requests[1].items.count, 1)
        XCTAssertNil(assistant.trouble)
    }

    func testStopEndsTheAnswer() async {
        let assistant = make()
        assistant.draft = "One"
        assistant.sendDraft()
        await until { service.requests.count == 1 }
        XCTAssertNil(AssistantStore(folder: folder).all().first?.turns.first?.ended) // it was on the disk before it went out
        assistant.press()
        await until { !assistant.isBusy }
        XCTAssertEqual(assistant.session?.turns.first?.problem, "stopped")
    }

    func testASessionThatWasCutOffIsClosedAtTheNextStart() throws {
        let old = AssistantSession(provider: .claude, model: "m", turns: [.init(asked: clock, question: "One", start: .typed)])
        try AssistantStore(folder: folder).save(old)
        let assistant = make()
        XCTAssertEqual(assistant.sessions.first?.turns.first?.problem, "cut")
        XCTAssertTrue(assistant.store.isClosed(old.id))
        XCTAssertEqual(assistant.store.parts.recordings().count, 0) // no sound, so it is no personal note
    }

    func testADeletionGoesToTheMacFirst() async throws {
        let assistant = make()
        service.will(tea)
        await type("One", assistant)
        let id = try XCTUnwrap(assistant.session?.id)
        assistant.close()
        struct Full: Error {}
        assistant.willDelete = { _ in throw Full() }
        assistant.delete(id)
        XCTAssertEqual(assistant.sessions.count, 1)
        var told: [UUID] = []
        assistant.willDelete = { told.append($0) }
        assistant.delete(id)
        XCTAssertEqual(told, [id])
        XCTAssertTrue(assistant.sessions.isEmpty)
        XCTAssertTrue(assistant.store.parts.files(of: id).isEmpty)
        XCTAssertTrue(AssistantStore(folder: folder).all().isEmpty)
    }

    func testADeletionOnTheMacDeletesHere() async throws {
        let assistant = make()
        service.will(tea)
        await type("One", assistant)
        assistant.close()
        assistant.deletedOnTheMac([UUID(), try XCTUnwrap(assistant.session?.id)])
        XCTAssertTrue(assistant.sessions.isEmpty)
        XCTAssertNil(assistant.session)
    }

    func testTheLogHasNoWordAndNoKey() async {
        let assistant = make()
        service.will([.text("Green tea"), .webSearch("tea shop"), .ended(.answer, calls: [], replay: [])], problem: nil)
        await type("Which tea?", assistant)
        service.will([], problem: .failed(400))
        await type("Which tea?", assistant)
        XCTAssertFalse(log.isEmpty)
        for word in ["tea", "sk-ant", "shop"] { XCTAssertFalse(log.contains { $0.localizedCaseInsensitiveContains(word) }, "\(log)") }
    }

    func testAnotherServiceBeginsANewSessionAndAsksAgain() async {
        let assistant = make()
        service.will(tea)
        await type("One", assistant)
        let first = assistant.session!.id
        try? keys.save(.chatGPT, Data("{}".utf8))
        assistant.settings.models["chatGPT"] = "m"
        assistant.look()
        assistant.use(.chatGPT)
        XCTAssertTrue(assistant.store.isClosed(first))
        assistant.draft = "Two"
        assistant.sendDraft()
        XCTAssertEqual(assistant.trouble, .notAgreed)
        XCTAssertEqual(service.requests.count, 1)
    }

    func testOnlyAKeyOfAnthropicIsTaken() {
        XCTAssertNotNil(AssistantKeys.claudeKey(" sk-ant-api03-abcdefghijkl\n"))
        for wrong in ["", "sk-proj-abcdefghijklmnopqrst", "sk-ant-", "sk-ant-api03 abcdefghijkl"] { XCTAssertNil(AssistantKeys.claudeKey(wrong), wrong) }
    }

    // MARK: The recordings

    private let calls: [AssistantEvent] = [.ended(.tools, calls: [.init(id: "1", name: "search_recordings", arguments: ["words": "tea"])], replay: ["call"])]
    private func library(isPrivate: Bool = false) -> AssistantSources {
        var one = LibraryRecording(id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, title: "Shop", source: .imported, startedAt: clock.addingTimeInterval(-3_600), endedAt: clock.addingTimeInterval(-3_000),
                                   transcriptSegments: [TranscriptSegment(startTime: 0, endTime: 5, text: "We buy green tea")])
        one.setPrivate(isPrivate)
        return AssistantSources(library: [one], changes: [], shown: [one], now: clock)
    }

    func testWithoutTheSecondYesTheServiceHasNoTools() async {
        let assistant = make()
        assistant.sources = { self.library() }
        service.will(calls, tea)
        await type("What did I say?", assistant)
        XCTAssertEqual(service.requests.first?.tools, [])
        XCTAssertFalse("\(service.requests)".contains("We buy green tea"))
        XCTAssertNil(assistant.session?.turns.first?.sources)
    }

    func testAnAnswerFromARecordingShowsItsSource() async {
        let assistant = make()
        assistant.letLook(.claude, true)
        assistant.sources = { self.library() }
        service.will(calls, tea)
        await type("What did I say?", assistant)
        XCTAssertEqual(service.requests.first?.tools.count, 3)
        XCTAssertTrue("\(service.requests.last!.items)".contains("We buy green tea"))
        XCTAssertEqual(assistant.session?.sources.map(\.title), ["Shop"])
        XCTAssertEqual(AssistantStore(folder: folder).all().first?.sources.count, 1)
        XCTAssertEqual(assistant.companies(thatGot: library().library![0]), ["Anthropic"])
        XCTAssertFalse(log.contains { $0.contains("tea") })
    }

    func testARecordingThatBecomesPrivateDuringTheAnswerStopsIt() async {
        let assistant = make()
        assistant.letLook(.claude, true)
        var looks = 0
        assistant.sources = {
            looks += 1
            return self.library(isPrivate: looks > 1) // marked after the search
        }
        service.will(calls, tea)
        await type("What did I say?", assistant)
        XCTAssertEqual(service.requests.count, 1) // the text did not go out
        XCTAssertEqual(assistant.session?.turns.first?.problem, AssistantProblem.withdrawn.kind)
        XCTAssertTrue(assistant.store.isClosed(assistant.session!.id))
    }

    func testARecordingThatBecomesPrivateLaterDoesNotGoOutAgain() async {
        let assistant = make()
        assistant.letLook(.claude, true)
        assistant.sources = { self.library() }
        service.will(calls, tea, tea)
        await type("What did I say?", assistant)
        let first = assistant.session!.id
        assistant.sources = { self.library(isPrivate: true) }
        await type("And then?", assistant)
        XCTAssertNotEqual(assistant.session?.id, first)
        XCTAssertFalse("\(service.requests.last!.items)".contains("We buy green tea"))
    }

    func testTheSwitchOffEndsTheSession() async {
        let assistant = make()
        assistant.letLook(.claude, true)
        assistant.sources = { self.library() }
        service.will(calls, tea, tea)
        await type("What did I say?", assistant)
        assistant.letLook(.claude, false)
        XCTAssertTrue(assistant.store.isClosed(assistant.session!.id))
        await type("And then?", assistant)
        XCTAssertEqual(service.requests.last?.tools, [])
        XCTAssertEqual(service.requests.last?.items.count, 1)
    }

    func testSettingsAndSessionsOfTheFirstVersionCanBeRead() throws {
        XCTAssertFalse(try JSONDecoder().decode(AssistantSettings.self, from: Data(#"{"provider":"claude","models":{},"agreed":["claude"],"speaks":true,"searchesWeb":true,"knowsPlan":false}"#.utf8)).looks(.claude))
        var old = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(AssistantSession.Turn(asked: clock, question: "One", start: .typed))) as? [String: Any])
        old["sources"] = nil
        XCTAssertNil(try JSONDecoder().decode(AssistantSession.Turn.self, from: JSONSerialization.data(withJSONObject: old)).sources)
    }

    // MARK: How far back

    /// A library with a recording of 10 days ago, and one of an hour ago.
    private let old = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
    private func wide(isPrivate: Bool = false) -> AssistantSources {
        var all = library()
        var one = LibraryRecording(id: old, title: "Old shop", source: .imported, startedAt: clock.addingTimeInterval(-10 * 86_400), endedAt: clock.addingTimeInterval(-10 * 86_400 + 600),
                                   transcriptSegments: [TranscriptSegment(startTime: 0, endTime: 5, text: "Old green tea")])
        one.setPrivate(isPrivate)
        all.library!.append(one)
        all.shown.append(one)
        all.knownSince = clock.addingTimeInterval(-90 * 86_400)
        return all
    }

    func testMoreTimeNeedsItsOwnYesAndBeginsANewSession() async {
        let assistant = make()
        assistant.letLook(.claude, true)
        assistant.sources = { self.wide() }
        service.will(calls, tea, calls, tea)
        await type("One", assistant)
        let first = assistant.session!.id
        XCTAssertFalse("\(service.requests)".contains("Old green tea"))
        assistant.reach(.month, for: .claude) // the picker alone
        XCTAssertEqual(assistant.settings.reach(.claude), .twoDays)
        assistant.reach(.month, for: .claude, yes: true)
        XCTAssertTrue(assistant.store.isClosed(first))
        await type("Two", assistant)
        XCTAssertNotEqual(assistant.session?.id, first)
        XCTAssertEqual(service.requests[2].items.count, 1)
        XCTAssertTrue(service.requests[2].instructions.contains("of the last 30 days"))
        XCTAssertTrue("\(service.requests.last!.items)".contains("Old green tea"))
        // Less needs no yes. Off and on again is 48 hours.
        assistant.reach(.week, for: .claude)
        XCTAssertEqual(assistant.settings.reach(.claude), .week)
        assistant.letLook(.claude, false)
        assistant.letLook(.claude, true)
        XCTAssertEqual(assistant.settings.reach(.claude), .twoDays)
    }

    func testTheUnknownTimeIsOpenOnlyForTheCompanyThatGotAYes() {
        let assistant = make(), since = clock.addingTimeInterval(-2 * 86_400)
        assistant.letLook(.claude, true)
        assistant.knownSince = { since }
        XCTAssertNil(assistant.unknown(before: .twoDays, for: .claude))
        XCTAssertEqual(assistant.unknown(before: .month, for: .claude), since)
        assistant.reach(.month, for: .claude, yes: true, unknown: since)
        XCTAssertNil(assistant.unknown(before: .month, for: .claude))
        XCTAssertEqual(assistant.unknown(before: .month, for: .chatGPT), since)
        let lost = clock
        assistant.knownSince = { lost }
        XCTAssertEqual(assistant.unknown(before: .month, for: .claude), lost)
    }

    // MARK: One attached recording

    private func attach(_ assistant: Assistant) { assistant.attach(old, title: "Old shop", start: clock.addingTimeInterval(-10 * 86_400)) }
    private var reads: [AssistantEvent] { [.ended(.tools, calls: [.init(id: "1", name: "read_recording", arguments: ["id": .string(old.uuidString)]), .init(id: "2", name: "search_recordings", arguments: ["words": "tea"])], replay: ["call"])] }

    func testAnAttachedRecordingGoesOutOnlyAfterItsYesAndAlone() async throws {
        let assistant = make() // "Look in my recordings" is off
        assistant.sources = { self.wide() }
        attach(assistant)
        assistant.draft = "What did we buy?"
        assistant.sendDraft()
        XCTAssertTrue(service.requests.isEmpty)
        XCTAssertEqual(assistant.draft, "What did we buy?")
        assistant.agreeToAttach(try XCTUnwrap(assistant.attached), to: .chatGPT) // another company than the card can name
        XCTAssertNil(assistant.attached?.agreed)
        assistant.agreeToAttach(try XCTUnwrap(assistant.attached), to: .claude)
        service.will(reads, tea)
        await type("What did we buy?", assistant)
        XCTAssertEqual(service.requests.first?.tools.map(\.name), ["search_recordings", "read_recording"])
        let sent = "\(service.requests.last!.items)"
        XCTAssertTrue(sent.contains("Old green tea"))
        XCTAssertFalse(sent.contains("We buy green tea"))
        XCTAssertFalse(assistant.settings.looks(.claude))
        XCTAssertNil(assistant.session?.turns.last?.unread)
    }

    func testTheYesForAnAttachmentEndsWithTheSession() async throws {
        let assistant = make()
        assistant.sources = { self.wide() }
        attach(assistant)
        assistant.agreeToAttach(try XCTUnwrap(assistant.attached), to: .claude)
        service.will(reads, tea, tea)
        await type("One", assistant)
        clock += Assistant.pause
        await type("Two", assistant)
        XCTAssertEqual(service.requests.count, 2)
        XCTAssertNotNil(assistant.attached)
        XCTAssertNil(assistant.attached?.agreed)
        // Without the recording, the next session has nothing of it.
        assistant.detach()
        await type("Three", assistant)
        XCTAssertEqual(service.requests.last?.tools, [])
        XCTAssertFalse("\(service.requests.last!.items)".contains("Old green tea"))
    }

    /// Each of these begins a new session, and that needs the card again.
    func testTheYesForAnAttachmentIsForOneSessionOnly() async throws {
        let ends: [(String, @MainActor (Assistant) -> Void)] = [
            ("another choice", { $0.settings.searchesWeb.toggle() }), ("another model", { $0.settings.models["claude"] = "claude-haiku-5-5" }),
            ("deleted", { $0.delete($0.session!.id) }), ("deleted on the Mac", { $0.deletedOnTheMac([$0.session!.id]) }),
            ("off and on", { $0.agree(to: .claude, false); $0.agree(to: .claude) }),
        ]
        for (name, end) in ends {
            let assistant = make()
            assistant.sources = { self.wide() }
            attach(assistant)
            assistant.agreeToAttach(try XCTUnwrap(assistant.attached), to: .claude)
            service.will(reads, tea)
            await type("One", assistant)
            let count = service.requests.count
            end(assistant)
            await type("Two", assistant)
            XCTAssertEqual(service.requests.count, count, name)
            XCTAssertNil(assistant.attached?.agreed, name)
            XCTAssertEqual(assistant.draft, "Two", name)
            // With a new yes it goes on.
            assistant.agreeToAttach(try XCTUnwrap(assistant.attached), to: .claude)
            service.will(tea)
            assistant.sendDraft()
            await until { !assistant.isBusy }
            XCTAssertEqual(service.requests.count, count + 1, name)
        }
        // Before the first question too.
        let assistant = make()
        assistant.sources = { self.wide() }
        attach(assistant)
        assistant.agreeToAttach(try XCTUnwrap(assistant.attached), to: .claude)
        assistant.agree(to: .claude, false)
        assistant.agree(to: .claude)
        XCTAssertNil(assistant.attached?.agreed)
    }

    func testAnAttachmentIsNeverPrivateAlsoLater() async throws {
        let assistant = make()
        assistant.sources = { self.wide(isPrivate: true) }
        attach(assistant)
        XCTAssertNil(assistant.attached)
        XCTAssertNotNil(assistant.trouble)
        assistant.sources = { self.wide() }
        attach(assistant)
        assistant.agreeToAttach(try XCTUnwrap(assistant.attached), to: .claude)
        assistant.sources = { self.wide(isPrivate: true) }
        await type("One", assistant)
        XCTAssertTrue(service.requests.isEmpty)
        XCTAssertNil(assistant.attached)
        XCTAssertEqual(assistant.draft, "One")
    }

    func testAnAttachmentWithoutAYesDoesNotWait() {
        let assistant = make()
        assistant.sources = { self.wide() }
        attach(assistant)
        assistant.leave()
        XCTAssertNil(assistant.attached)
    }

    // MARK: Speech

    private let both: [AssistantEvent] = [.text("<spo"), .text("ken>Buy green tea.</spoken>\n\n## Tea"), .text("\n- Green\n- Black"), .ended(.answer, calls: [], replay: ["green"])]

    private func hear(_ words: String, _ assistant: Assistant) async {
        if assistant.isSpeaking { assistant.press() } // the first press stops the voice
        assistant.press()
        await until { assistant.state == .listening }
        ear.output?.yield(words)
        await until { assistant.heard == words }
        assistant.press()
        await until { !assistant.isBusy }
    }

    func testSpeechFollowsTheQuestion() async {
        // typed, spoken to the iPhone, spoken through a headset
        for (choice, speaks) in [(nil, [false, false, true]), (.always, [false, true, true]), (.never, [false, false, false])] as [(AssistantSpeech?, [Bool])] {
            let assistant = make()
            assistant.settings.speech = choice
            for (place, speaks) in speaks.enumerated() {
                mouth.said = []
                service.will(both)
                ear.isHeadset = place == 2
                if place == 0 { await type("Which tea?", assistant) } else { await hear("Which tea?", assistant) }
                XCTAssertEqual(mouth.said, speaks ? ["Buy green tea."] : [], "\(String(describing: choice)) \(place)")
                XCTAssertEqual(assistant.session?.turns.last?.answer, "Buy green tea.\n\n## Tea\n- Green\n- Black")
                guard case .question(let text, _)? = service.requests.last?.items.last else { return XCTFail() }
                XCTAssertTrue(text.contains(speaks ? "Form: spoken]" : "Form: written]"))
            }
            // One session, so the service sees the same beginning each time.
            XCTAssertEqual(Set(service.requests.suffix(3).map(\.instructions)).count, 1)
            XCTAssertEqual(service.requests.last?.items.count, 5)
            assistant.newSession()
        }
    }

    /// The form that ChatGPT gives after a web search, in small pieces.
    func testASourceOfTheWebIsNotSpokenAndTheHistoryKeepsIt() async {
        let source = "([twinings.co.uk](https://twinings.co.uk/collections/redbush-rooibos-tea?utm_source=openai))"
        for text in ["<spoken>Rooibos has no caffeine. Chamomile is good too. \(source)</spoken>", "Rooibos has no caffeine. Chamomile is good too. \(source)"] {
            let assistant = make(), words = Array(text)
            ear.isHeadset = true
            mouth.said = []
            let pieces = stride(from: 0, to: words.count, by: 7).map { AssistantEvent.text(String(words[$0..<min($0 + 7, words.count)])) }
            service.will(pieces + [.ended(.answer, calls: [], replay: [.string(text)])], tea)
            await hear("Which tea?", assistant)
            XCTAssertEqual(mouth.said, ["Rooibos has no caffeine.", "Chamomile is good too."])
            XCTAssertTrue(assistant.session!.turns[0].answer.contains(source))
            await type("And now?", assistant)
            XCTAssertEqual(service.requests.last?.items[1], .replay([.string(text)]))
            assistant.newSession()
        }
    }

    private static let diagram = #"""
    ```diagram
    {"kind": "mindmap", "title": "Tea", "boxes": [{"id": "a", "text": "Tea"}, {"id": "b", "text": "Green"}], "lines": [{"from": "a", "to": "b"}]}
    ```
    """#

    func testTheDataOfADiagramIsNotSpokenAndTheHistoryKeepsIt() async {
        for (text, said) in [("<spoken>It is on the screen.</spoken>\n\n" + Self.diagram, ["It is on the screen."]), ("Here it is.\n\n" + Self.diagram, ["Here it is.", "A diagram is on the screen."]),
                             (Self.diagram, ["A diagram is on the screen."]), ("<spoken>Look.\n" + Self.diagram + "\n</spoken>", ["Look."])] {
            let assistant = make(), words = Array(text)
            ear.isHeadset = true
            mouth.said = []
            let pieces = stride(from: 0, to: words.count, by: 7).map { AssistantEvent.text(String(words[$0..<min($0 + 7, words.count)])) }
            service.will(pieces + [.ended(.answer, calls: [], replay: [.string(text)])], tea)
            await hear("Draw it", assistant)
            XCTAssertEqual(mouth.said, said)
            await type("And now?", assistant)
            XCTAssertEqual(service.requests.last?.items[1], .replay([.string(text)]))
            assistant.newSession()
        }
    }

    // MARK: A picture for other people

    func testTheNoticeAndTheDraftMarkAlsoCountForALaterAnswer() async throws {
        let start = clock.addingTimeInterval(-3_600)
        var one = LibraryRecording(title: "Tea house", source: .imported, startedAt: start, endedAt: start.addingTimeInterval(60))
        var library: [LibraryRecording]? = [one]
        var first = AssistantSession.Turn(asked: clock, question: "What?", start: .typed), second = first, other = first
        (second.id, other.id) = (UUID(), UUID())
        first.sources = [.init(id: one.id.uuidString, title: "Tea house", start: start, end: start.addingTimeInterval(9), isDraft: false)]
        first.usedDraft = true
        try AssistantStore(folder: folder).save(AssistantSession(provider: .claude, model: "one", turns: [other, first, second]))
        let assistant = make()
        assistant.sources = { AssistantSources(library: library, changes: [], shown: library ?? [], now: self.clock) }
        await until { assistant.sessions.first?.turns.count == 3 }
        XCTAssertFalse(assistant.sharing(of: other).usedDraft)
        XCTAssertTrue(assistant.sharing(of: first).usedDraft && assistant.sharing(of: second).usedDraft)
        XCTAssertNil(assistant.sharing(of: second).notice())
        one.setPrivate(true)
        // The same button, and the mark is new.
        let sharing = assistant.sharing(of: second)
        library = [one]
        XCTAssertTrue(try XCTUnwrap(sharing.notice()).contains("Private now"))
        XCTAssertNil(assistant.sharing(of: other).notice())
        library = nil
        XCTAssertTrue(try XCTUnwrap(sharing.notice()).contains("cannot tell"))
        // An answer that is in no session.
        XCTAssertNotNil(assistant.sharing(of: .init(asked: clock, question: "", start: .typed)).notice())
    }

    func testThePictureHasTheMarkOfADraftAndIsNeverTooLarge() throws {
        func diagram(_ count: Int, _ kind: String) throws -> Diagram {
            let boxes = (0..<count).map { #"{"id":"\#($0)","text":"\#(String(repeating: "चाय తేనీరు ", count: 6))"}"# }, lines = (1..<count).map { #"{"from":"\#($0 - 1)","to":"\#($0)"}"# }
            guard case .drawing(let one) = Diagram.read(#"{"kind":"\#(kind)","boxes":[\#(boxes.joined(separator: ","))],"lines":[\#(lines.joined(separator: ","))]}"#) else { throw CancellationError() }
            return one
        }
        let small = try diagram(2, "steps")
        XCTAssertGreaterThan(DiagramPicture.shared(small, usedDraft: true).size.height, DiagramPicture.shared(small, usedDraft: false).size.height + 20)
        for kind in ["steps", "mindmap"] {
            let image = DiagramPicture.shared(try diagram(60, kind), usedDraft: true)
            XCTAssertLessThanOrEqual(image.size.width * image.scale * image.size.height * image.scale, 16_100_000)
        }
    }

    func testAnAnswerWithoutAPartForTheEarIsShortWhenSpoken() async {
        let assistant = make()
        ear.isHeadset = true
        service.will([.text("One is the first. Two is the second. Three is the third. Four is the fourth. Five is the fifth."), .ended(.answer, calls: [], replay: [])])
        await hear("Count", assistant)
        XCTAssertEqual(mouth.said, ["One is the first.", "Two is the second.", "Three is the third."])
    }

    func testASwitchThatWasOffInTheFirstVersionStaysOff() throws {
        func settings(_ speaks: Bool) throws -> AssistantSettings { try JSONDecoder().decode(AssistantSettings.self, from: Data(#"{"provider":"claude","models":{},"agreed":["claude"],"looking":["claude"],"speaks":\#(speaks),"searchesWeb":true,"knowsPlan":false}"#.utf8)) }
        XCTAssertEqual(try settings(false).speaking, .never)
        XCTAssertEqual(try settings(true).speaking, .headset)
        XCTAssertEqual(try settings(true).reach(.claude), .twoDays)
    }

    func testTheBestVoiceIsTakenAndAChoiceGoesFirst() {
        func voice(_ id: String, _ language: String, _ quality: AssistantVoices.Voice.Quality) -> AssistantVoices.Voice { .init(id: id, name: id, language: language, quality: quality) }
        let all = [voice("a", "en-US", .normal), voice("b", "en-GB", .better), voice("c", "en-US", .best), voice("d", "en-IN", .best), voice("e", "hi-IN", .normal)]
        XCTAssertEqual(AssistantVoices.pick("en", of: all, chosen: nil, regions: ["en-IN"])?.id, "d")
        XCTAssertEqual(AssistantVoices.pick("en", of: all, chosen: nil, regions: ["en-US"])?.id, "c")
        XCTAssertEqual(AssistantVoices.pick("en", of: all, chosen: "a", regions: [])?.id, "a")
        XCTAssertEqual(AssistantVoices.pick("en", of: all, chosen: "gone", regions: ["en-IN"])?.id, "d")
        XCTAssertNil(AssistantVoices.pick("hi", of: all, chosen: nil, regions: [])) // iOS knows better
    }

    func testAnAnswerHasNoPictureToLoad() {
        let text = AnswerView.inline("See ![a](https://example.com/a.png) and [b](https://example.com/b)")
        XCTAssertFalse(text.runs.contains { $0.imageURL != nil })
    }

    // MARK: The sign-in page

    func testTheListenerGivesTheCallbackAndAnswersThePage() async throws {
        let listener = try SignInListener()
        defer { listener.stop() }
        let port = try await listener.start()
        let page = Task { try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/auth/callback?state=a&code=b")!) }
        for await request in listener.requests {
            XCTAssertEqual(request.target, "/auth/callback?state=a&code=b")
            request.answer(true)
            break
        }
        let (body, answer) = try await page.value
        XCTAssertEqual((answer as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertTrue(String(decoding: body, as: UTF8.self).contains("Chinwaggle"))
    }

    func testAPageThatThePersonClosesEndsTheSignIn() async {
        struct Wire: AssistantWire { func open(_ request: URLRequest) async throws -> AssistantReply { throw AssistantProblem.noInternet } }
        let assistant = make(), wire = Wire()
        let connection = ChatGPTConnection(assistant: assistant, wire: wire, tokens: ChatGPTConnection.tokens(keys, wire))
        for _ in 0..<2 { // it must also begin again
            connection.begin()
            await until { connection.page != nil }
            connection.page = nil // SwiftUI does this first
            connection.closed()
            await until { !connection.isWorking }
            XCTAssertNil(connection.problem)
        }
    }

    func testARequestLineIsReadOnlyWhenItIsComplete() {
        XCTAssertNil(SignInListener.target(Data("GET /auth/callback?a=1".utf8)))
        XCTAssertEqual(SignInListener.target(Data("GET /a?b=1 HTTP/1.1\r\nHost: x".utf8)), "/a?b=1")
        XCTAssertNil(SignInListener.target(Data("POST /a HTTP/1.1\r\n".utf8)))
    }

    func testASignOutDoesNotComeBackWithALateRefresh() async throws {
        final class Wire: AssistantWire {
            func open(_ request: URLRequest) async throws -> AssistantReply {
                AssistantReply(status: 200, body: AsyncThrowingStream { output in
                    output.yield(Data(#"{"access_token":"new","refresh_token":"new","expires_in":3600}"#.utf8))
                    output.finish()
                })
            }
        }
        let keys = MadeUpAssistant.keys()
        let old = ChatGPTAccount(clientID: "c", subject: "s", idToken: "", accessToken: "old", refreshToken: "old", expires: .distantPast)
        try keys.save(old)
        // The account is read, and then a sign-out comes before the new one is stored.
        let slow = AssistantKeys(load: { name in
            defer { try? keys.delete(name) }
            return try keys.load(name)
        }, save: keys.save, delete: keys.delete)
        let token = try await ChatGPTConnection.tokens(slow, Wire()).token()
        XCTAssertEqual(token, "new")
        XCTAssertNil(try keys.account())
    }
}
