import Domain
import Foundation
import XCTest
@testable import Pendant
@testable import PendantKit

/// Each rule of what an AI service may see. A mistake here lets private words out.
final class AssistantSourcesTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    /// Minutes before now.
    private func ago(_ minutes: Double) -> Date { now.addingTimeInterval(-minutes * 60) }

    private func recording(_ title: String = "Tea", from: Double, to: Double, words: String? = "We like tea", isPrivate: Bool = false, source: RecordingSource = .pendant(deviceName: "Pendant")) -> LibraryRecording {
        var one = LibraryRecording(title: title, source: source, startedAt: ago(from), endedAt: ago(to), processingState: words == nil ? .captured : .ready,
                                   transcriptSegments: words.map { [TranscriptSegment(startTime: 0, endTime: 5, text: $0, speaker: "Speaker 1")] } ?? [], speakerNames: ["Speaker 1": "Asha"])
        one.setPrivate(isPrivate)
        return one
    }
    private func line(_ minutes: Double, _ text: String = "tea draft", seconds: TimeInterval = 5) -> QuickText.Line { .init(id: UUID(), start: ago(minutes), end: ago(minutes).addingTimeInterval(seconds), text: text) }
    private func text(_ lines: [QuickText.Line]) -> QuickText {
        QuickText(id: "one", pages: [], start: lines.first!.start, through: lines.last!.end, language: "en", madeAt: now, lines: lines)
    }
    private func local(_ from: Double, _ to: Double) -> LocalRecording { LocalRecording(id: "local", start: ago(from), end: ago(to), pages: [], audio: (from - to) * 60) }
    private func live(_ minutes: Double, _ text: String = "tea live") -> LiveLine { LiveLine(start: ago(minutes), end: ago(minutes).addingTimeInterval(5), text: text) }
    private func change(_ edit: PhoneEdit, _ one: LibraryRecording, _ state: ChangeQueue.Item.State) -> ChangeQueue.Item {
        var item = ChangeQueue.Item(change: PhoneChange(recordingID: one.id, edit: edit), title: "")
        item.state = state
        return item
    }
    private func sources(_ library: [LibraryRecording]?, changes: [ChangeQueue.Item]? = []) -> AssistantSources { AssistantSources(library: library, changes: changes, shown: library ?? [], now: now) }
    private func allText(_ sources: AssistantSources) -> String { (sources.documents() ?? []).flatMap(\.lines).map(\.text).joined(separator: "|") }

    func testOnlyRecordingsOfTheLast48Hours() {
        let new = recording("New", from: 47 * 60, to: 46 * 60), old = recording("Old", from: 48 * 60 + 1, to: 47 * 60)
        XCTAssertEqual(sources([new, old]).documents()?.map(\.title), ["New"])
    }

    func testNeverAPrivateRecording() {
        XCTAssertEqual(sources([recording(from: 60, to: 30, isPrivate: true)]).documents(), [])
    }

    func testAChangeOfTheMarkInEachStateIsPrivate() {
        let one = recording(from: 60, to: 30)
        var marked = one
        marked.setPrivate(true)
        for state in [ChangeQueue.Item.State.waiting, .done, .needsDecision, .notFound, .refused] {
            XCTAssertEqual(sources([one], changes: [change(.privateMark(true, on: one), one, state)]).documents(), [], "\(state)")
            // The person takes the mark away, and the screen shows it without the mark already.
            var removal = sources([marked], changes: [change(.privateMark(false, on: marked), marked, state)])
            removal.shown = [one]
            XCTAssertEqual(removal.documents(), [], "\(state)")
        }
        XCTAssertEqual(sources([one], changes: [change(.title(old: "a", new: "b"), one, .waiting)]).documents()?.count, 1)
    }

    /// Before a picture of an answer goes to other people.
    func testTheAppKnowsThatWordsOfAnAnswerArePrivateNow() {
        let one = recording(from: 60, to: 30), draft = AssistantSession.Source(id: "draft", title: "", start: ago(50), end: ago(49), isDraft: true)
        var marked = one
        marked.setPrivate(true)
        let used = [AssistantSession.Source(id: one.id.uuidString, title: "Tea", start: ago(60), end: ago(59), isDraft: false)]
        XCTAssertEqual(sources([one]).arePrivate(used), false)
        XCTAssertEqual(sources([marked]).arePrivate(used), true)
        XCTAssertEqual(sources([one], changes: [change(.privateMark(true, on: one), one, .waiting)]).arePrivate(used), true)
        // The draft has no recording. Only its time tells.
        XCTAssertEqual(sources([marked]).arePrivate([draft]), true)
        XCTAssertEqual(sources([one]).arePrivate([draft]), false)
        // The draft and its recording are gone. It could be private before that.
        XCTAssertNil(sources([]).arePrivate([draft]))
        // The draft is still here, and its recording was deleted on the Mac, with a mark that this iPhone never saw.
        var left = sources([])
        (left.texts, left.seen) = ([text([line(50)])], [.init(id: one.id, start: one.startedAt, end: one.endedAt!, isPrivate: false, isPendant: true)])
        XCTAssertNil(left.arePrivate([draft]))
        // Nobody can say it.
        XCTAssertNil(sources([]).arePrivate(used))
        XCTAssertNil(sources(nil).arePrivate(used))
        XCTAssertNil(sources([one], changes: nil).arePrivate(used))
        XCTAssertEqual(sources(nil).arePrivate([]), false)
        // It was private, and it is deleted.
        var gone = sources([])
        gone.seen = [.init(id: one.id, start: one.startedAt, end: one.endedAt!, isPrivate: true, isPendant: true)]
        XCTAssertEqual(gone.arePrivate(used), true)
    }

    func testNothingWhenNobodyKnowsWhatIsPrivate() {
        var one = sources(nil)
        (one.texts, one.local) = ([text([line(10)])], [local(11, 9)])
        XCTAssertNil(one.documents())
        XCTAssertNil(sources([recording(from: 60, to: 30)], changes: nil).documents())
        XCTAssertEqual(AssistantLookups(sources: one).run("search_recordings", ["words": "tea"]).text, AssistantLookups.unknown)
        XCTAssertFalse(one.allows([.init(id: "live", title: "", start: now, end: now, isDraft: true)]))
    }

    func testNoDraftAndNoLiveTextInTheTimeOfAPrivateRecordingOfAnyDevice() {
        for source in [RecordingSource.pendant(deviceName: "Pendant"), .imported] {
            var one = sources([recording(from: 60, to: 30, isPrivate: true, source: source)])
            one.texts = [text([line(61, "before"), line(45, "secret"), line(20, "after")])]
            one.local = [local(62, 10)]
            one.live = [live(40, "secret live"), live(5, "now")]
            // The sound goes on without a pause after the private recording, so "after" belongs to it.
            XCTAssertEqual(Set(allText(one).split(separator: "|")), ["now", "before"])
            one.local = [local(62, 61.5), local(20, 10)]
            XCTAssertEqual(Set(allText(one).split(separator: "|")), ["now", "after"])
        }
    }

    func testAPrivateRecordingThatStillRunsKeepsItsNewWords() {
        var one = sources([recording(from: 60, to: 30, isPrivate: true)])
        // Each pause is shorter than two minutes. Then there is a longer one.
        one.live = [live(29, "a"), live(27.5, "b"), live(26, "c"), live(20, "free")]
        XCTAssertEqual(allText(one), "free")
        // The text has a hole, but the sound does not.
        one.live = [live(12, "still secret")]
        one.local = [local(30, 10)]
        XCTAssertEqual(allText(one), "")
    }

    /// The Pendant recorded from 60 to 30 minutes ago, with a line in each of these minutes.
    private func long(_ minutes: [Double] = [59, 47, 45, 43, 35]) -> LibraryRecording {
        var one = recording("Secret plan", from: 60, to: 30)
        one.transcriptSegments = minutes.map { TranscriptSegment(startTime: (60 - $0) * 60, endTime: (60 - $0) * 60 + 5, text: "tea \(Int($0))") }
        return one
    }

    func testAPrivateNoteClosesItsTimeInTheMacsTextOfALongRecording() {
        let long = long(), note = recording("Note", from: 48, to: 44, isPrivate: true, source: .imported)
        var one = sources([long, note])
        // The same talk goes on in the drafts: that hides drafts, but not the Mac's text after the note.
        one.texts = [text([line(47), line(44), line(43), line(42), line(41)])]
        XCTAssertEqual(allText(one), "tea 59|tea 43|tea 35")
        // The Mac made the title from all of the words.
        XCTAssertEqual(one.documents()?.map(\.title), [AssistantSources.partTitle])
        for (name, arguments) in [("read_recording", ["id": .string(long.id.uuidString)]), ("search_recordings", ["words": "tea"]), ("search_recordings", ["words": "secret"])] as [(String, JSONValue)] {
            let found = AssistantLookups(sources: one).run(name, arguments)
            XCTAssertFalse(found.text.contains("tea 47") || found.text.contains("tea 45") || found.text.contains("Secret"), name)
            // The private time in the middle does not end the session.
            XCTAssertTrue(one.allows(found.sources), name)
        }
        XCTAssertEqual(AssistantLookups(sources: one).run("read_recording", ["id": .string(long.id.uuidString)]).sources.count, 2)
    }

    func testAMarkOnOneOfTwoDevicesIsEnough() {
        let pendant = recording(from: 60, to: 30), glasses = recording("Note", from: 60, to: 31, words: "same tea", source: .imported)
        XCTAssertEqual(sources([pendant, glasses]).documents()?.count, 2)
        for one in [pendant, glasses] {
            XCTAssertEqual(sources([pendant, glasses], changes: [change(.privateMark(true, on: one), one, .waiting)]).documents(), [])
        }
    }

    func testAMarkBetweenTwoQuestionsEndsTheSessionThatUsedTheOtherRecording() {
        let long = long(), note = recording("Note", from: 48, to: 44, source: .imported), read: JSONValue = ["id": .string(long.id.uuidString)]
        let before = sources([long, note]), after = sources([long, note], changes: [change(.privateMark(true, on: note), note, .waiting)])
        let all = AssistantLookups(sources: before).run("read_recording", read).sources
        XCTAssertTrue(before.allows(all))
        XCTAssertFalse(after.allows(all))
        // Only words of another time went out, but with the title.
        let part = AssistantSession.Source(id: long.id.uuidString, title: long.title, start: ago(35), end: ago(35).addingTimeInterval(5), isDraft: false,
                                           digest: AssistantSources.digest(before.documents()!.first { $0.id == long.id.uuidString }!.lines, from: ago(35), to: ago(35).addingTimeInterval(5)))
        XCTAssertTrue(before.allows([part]))
        XCTAssertFalse(after.allows([part]))
        // A note of another time changes nothing.
        let other = recording("Note", from: 20, to: 10, isPrivate: true, source: .imported)
        XCTAssertTrue(sources([long, other]).allows(all))
    }

    func testALineThatMeetsOnlyTheEdgeOfAPrivateTimeStaysHere() {
        // Lines at 48:03 to 47:58 and at 44:02 to 43:57 reach over the edges.
        let long = long([50, 48.05, 46, 44.03, 42]), note = recording("Note", from: 48, to: 44, isPrivate: true, source: .imported)
        XCTAssertEqual(allText(sources([long, note])), "tea 50|tea 42")
    }

    func testThePrivateTimeGoesOnWithSoundThatTheMacDoesNotHaveYet() {
        let glasses = recording("Note", from: 60, to: 20, words: nil, source: .imported)
        var written = glasses
        written.transcriptSegments = [TranscriptSegment(startTime: 60, endTime: 65, text: "private"), TranscriptSegment(startTime: 1_980, endTime: 1_985, text: "goes on"), TranscriptSegment(startTime: 2_390, endTime: 2_395, text: "next")]
        var one = sources([written, recording(from: 60, to: 30, isPrivate: true)])
        XCTAssertEqual(allText(one), "goes on|next")
        one.local = [local(29, 25)]
        XCTAssertEqual(allText(one), "next")
    }

    @MainActor func testAPrivateRecordingThatIsDeletedStillClosesTheOtherOne() {
        let long = long(), note = recording("Note", from: 48, to: 44, isPrivate: true, source: .imported)
        var one = sources([long])
        one.seen = after([sources([long, note]), one])
        XCTAssertEqual(allText(one), "tea 59|tea 43|tea 35")
        // Deleted without the mark: the other recording was not private.
        let open = recording("Note", from: 48, to: 44, source: .imported)
        one.seen = after([sources([long, open]), sources([long])])
        XCTAssertEqual(allText(one), "tea 59|tea 47|tea 45|tea 43|tea 35")
    }

    func testAPrivatePersonalNoteIsCheckedByItsID() {
        let id = UUID(), clip = SoundRecording(id: id, start: ago(60), end: ago(59), audio: 60, isClosed: true, damaged: 0)
        var row = recording(from: 60, to: 59, words: nil, isPrivate: true, source: .imported)
        row = LibraryRecording(id: id, title: "", source: .imported, startedAt: row.startedAt, endedAt: row.endedAt, tags: row.tags)
        var one = sources([row])
        one.sounds = [.init(recording: clip, device: "Glasses", lines: [line(59.9, "secret note")])]
        XCTAssertEqual(allText(one), "")
        one = sources([])
        one.sounds = [.init(recording: clip, device: "Glasses", lines: [line(59.9, "my note")])]
        XCTAssertEqual(allText(one), "my note")
        one.deleted = [id]
        XCTAssertEqual(allText(one), "")
    }

    func testLiveTextOfAPersonalNoteFollowsTheRulesOfThatNote() {
        let id = UUID()
        func now(_ library: [LibraryRecording] = []) -> AssistantSources {
            var one = sources(library)
            (one.live, one.lastLiveNote, one.noteDevice) = ([live(2, "my note")], id, "Glasses")
            return one
        }
        func row(isPrivate: Bool = false, words: String? = nil) -> LibraryRecording {
            var row = LibraryRecording(id: id, title: "", source: .imported, startedAt: ago(5), endedAt: ago(1), transcriptSegments: words.map { [TranscriptSegment(startTime: 0, endTime: 5, text: $0)] } ?? [])
            row.setPrivate(isPrivate)
            return row
        }
        // It runs, and is not in the list yet. The text of the Mac for the Pendant is of other sound.
        let running = now([recording(from: 5, to: 1)])
        XCTAssertEqual(running.documents()?.first { $0.id == "live" }?.device, "Glasses")
        XCTAssertTrue(allText(running).contains("my note"))
        let used = AssistantLookups(sources: running).run("live_text", [:]).sources
        XCTAssertEqual(used.map(\.id), [id.uuidString])
        XCTAssertTrue(running.allows(used))
        // After its end.
        var ended = now()
        ended.live = []
        ended.sounds = [.init(recording: SoundRecording(id: id, start: ago(5), end: ago(1), audio: 240, isClosed: true, damaged: 0), device: "Glasses", lines: [line(2, "my note")])]
        XCTAssertTrue(ended.allows(used))
        // Deleted, while the Pendant has a draft of the same time.
        var deleted = now()
        (deleted.live, deleted.deleted, deleted.texts) = ([], [id], [text([line(2, "other sound")])])
        XCTAssertFalse(deleted.allows(used))
        XCTAssertEqual(allText(now([row(isPrivate: true)])), "")
        XCTAssertFalse(now([row(isPrivate: true)]).allows(used))
        XCTAssertEqual(allText(now([row(words: "Text of the Mac")])), "Text of the Mac")
    }

    func testAnOldPersonalNoteDoesNotHideTheLiveTextOfThePendant() {
        var one = sources([])
        (one.live, one.lastLiveNote, one.deleted) = ([live(2, "now")], UUID(), [])
        one.deleted = [one.lastLiveNote!]
        XCTAssertEqual(one.documents()?.map(\.device), ["Pendant"])
        one.deleted = []
        one.sounds = [.init(recording: SoundRecording(id: one.lastLiveNote!, start: ago(60), end: ago(50), audio: 600, isClosed: true, damaged: 0), device: "Glasses", lines: [])]
        XCTAssertEqual(one.documents()?.map(\.device), ["Pendant"])
    }

    func testTheTextOfTheMacWinsAndADraftSaysSo() {
        var done = sources([recording(from: 60, to: 30)])
        done.texts = [text([line(59, "draft words")])]
        XCTAssertEqual(allText(done), "We like tea")
        XCTAssertEqual(done.documents()?.first?.lines.first?.speaker, "Asha")
        var waiting = sources([recording(from: 60, to: 30, words: nil)])
        waiting.texts = [text([line(59, "draft words")])]
        XCTAssertEqual(allText(waiting), "draft words")
        let found = AssistantLookups(sources: waiting).run("search_recordings", ["words": "draft"])
        XCTAssertTrue(found.text.contains(" [draft] draft words"))
        XCTAssertEqual(found.sources.map(\.isDraft), [true])
    }

    func testADeletedRecordingIsGone() {
        let one = recording(from: 60, to: 30)
        XCTAssertEqual(sources([one], changes: [change(.delete(seenUpdatedAt: now, seenEndedAt: nil), one, .waiting)]).documents(), [])
        var here = sources([one])
        here.deleted = [one.id]
        XCTAssertEqual(here.documents(), [])
    }

    func testASessionOfTheAssistantDoesNotHideTheTalkAroundIt() {
        let row = recording("Question", from: 20, to: 19, words: "secret question", isPrivate: true, source: .imported)
        var one = sources([row])
        one.live = [live(19.5, "free")]
        XCTAssertEqual(allText(one), "") // any other private recording does
        one.sessions = [row.id]
        XCTAssertEqual(allText(one), "free")
    }

    func testNoDraftInTheTimeOfADeletedRecording() {
        let one = recording(from: 60, to: 30)
        var gone = sources([one], changes: [change(.delete(seenUpdatedAt: now, seenEndedAt: nil), one, .waiting)])
        (gone.texts, gone.local) = ([text([line(45, "deleted")])], [local(60, 30)])
        XCTAssertEqual(allText(gone), "")
    }

    // MARK: After it went out

    func testARecordingThatBecomesPrivateOrIsDeletedEndsTheSession() {
        let one = recording(from: 60, to: 30), used = AssistantLookups(sources: sources([one])).run("search_recordings", ["words": "tea"]).sources
        XCTAssertTrue(sources([one]).allows(used))
        XCTAssertTrue(sources(nil, changes: nil).allows([]))
        XCTAssertFalse(sources([]).allows(used))
        XCTAssertFalse(sources([one], changes: [change(.privateMark(true, on: one), one, .waiting)]).allows(used))
        XCTAssertFalse(sources([one], changes: [change(.delete(seenUpdatedAt: now, seenEndedAt: nil), one, .waiting)]).allows(used))
        XCTAssertFalse(sources([one], changes: nil).allows(used))
    }

    func testADraftWhoseTimeBecomesPrivateEndsTheSession() {
        let used = [AssistantSession.Source(id: "local", title: "", start: ago(50), end: ago(45), isDraft: true)]
        var one = sources([])
        XCTAssertFalse(one.allows(used)) // the person deleted it
        one.texts = [text([line(47)])]
        XCTAssertTrue(one.allows(used))
        // The Mac has its text now.
        XCTAssertTrue(sources([recording(from: 60, to: 30)]).allows(used))
        XCTAssertFalse(sources([recording(from: 60, to: 30, isPrivate: true)]).allows(used))
    }

    /// A new library of the Mac, as `LibraryStore` gives it.
    @MainActor private func after(_ steps: [AssistantSources]) -> [SeenRecordings.Row] {
        let seen = SeenRecordings()
        steps.forEach { seen.look(at: $0) }
        return seen.rows
    }

    @MainActor func testTheTimeOfARecordingThatIsGoneOnTheMacStaysClosed() {
        for isPrivate in [true, false] {
            var one = sources([]), old = sources([recording(from: 60, to: 30, isPrivate: isPrivate)])
            old.live = [live(40, "gone"), live(29, "goes on")]
            (one.live, one.seen) = (old.live + [live(5, "now")], after([old, one]))
            XCTAssertEqual(allText(one), isPrivate ? "now" : "goes on|now")
        }
    }

    @MainActor func testAPartThatIsCutOffAndDeletedStaysClosed() {
        let one = recording(from: 60, to: 30)
        var short = one
        short.endedAt = ago(45)
        var now = sources([short])
        now.live = [live(40, "deleted part"), live(5, "now")]
        now.seen = after([sources([one]), now])
        XCTAssertFalse(allText(now).contains("deleted part"))
        XCTAssertTrue(allText(now).contains("now"))
    }

    @MainActor func testTwoRecordingsThatAreJoinedCloseNothing() {
        var one = sources([recording(from: 60, to: 30, words: nil)])
        one.texts = [text([line(50, "joined")])]
        one.seen = after([sources([recording(from: 60, to: 46, words: nil), recording(from: 45, to: 30, words: nil)]), one])
        XCTAssertEqual(allText(one), "joined")
    }

    @MainActor func testAListOfTimesThatCannotBeReadClosesThePast() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("{".utf8).write(to: file)
        let seen = SeenRecordings()
        seen.open(file: file, now: ago(10))
        var one = sources([])
        (one.live, one.seen) = ([live(20, "old"), live(2, "now")], seen.rows)
        XCTAssertEqual(allText(one), "now")
        seen.look(at: one)
        let again = SeenRecordings()
        again.open(file: file)
        XCTAssertEqual(again.rows, seen.rows)
        XCTAssertEqual(seen.rows.count, 1)
    }

    func testWordsThatWereCutOffOrHiddenDoNotGoOutAgain() {
        var one = recording(from: 60, to: 30)
        one.transcriptSegments = [TranscriptSegment(startTime: 0, endTime: 5, text: "We like tea"), TranscriptSegment(startTime: 900, endTime: 905, text: "A secret")]
        let used = AssistantLookups(sources: sources([one])).run("read_recording", ["id": .string(one.id.uuidString)]).sources
        XCTAssertTrue(sources([one]).allows(used))
        var hidden = one, cut = one, named = one
        hidden.hiddenSegmentIDs = [one.transcriptSegments[1].id]
        cut.transcriptSegments.removeLast()
        named.title = "Another title"
        XCTAssertFalse(sources([hidden]).allows(used))
        XCTAssertFalse(sources([cut]).allows(used))
        XCTAssertTrue(sources([named]).allows(used))
    }

    /// A private time in the middle must not end each session.
    func testAPassageAroundAPrivateTimeCanGoOn() {
        var one = sources([recording(from: 60, to: 55, isPrivate: true)])
        one.live = [live(65, "tea before"), live(57, "tea secret"), live(40, "tea after")]
        for (name, arguments) in [("read_recording", ["id": "live"]), ("search_recordings", ["words": "tea"])] as [(String, JSONValue)] {
            let found = AssistantLookups(sources: one).run(name, arguments)
            XCTAssertFalse(found.text.contains("secret"))
            XCTAssertEqual(found.sources.count, 2, name)
            XCTAssertTrue(one.allows(found.sources), name)
        }
    }

    func testASessionOfTheAssistantIsNeverASource() {
        var row = recording("Question", from: 20, to: 19, words: "private words again", source: .imported) // the person took the mark away
        row.device = AssistantSession.device
        XCTAssertEqual(sources([row]).documents(), [])
    }

    func testTheTextOfTheMacWinsOverTheLiveText() {
        var row = recording(from: 60, to: 30)
        row.transcriptSegments.append(TranscriptSegment(startTime: 600, endTime: 605, text: "hidden on the Mac"))
        row.hiddenSegmentIDs = [row.transcriptSegments[1].id]
        var one = sources([row])
        one.live = [live(50, "hidden live"), live(5, "now")]
        XCTAssertEqual(Set(allText(one).split(separator: "|")), ["We like tea", "now"])
    }

    func testATimeInTheFutureIsNotInTheLast48Hours() {
        var one = sources([recording(from: -60, to: -90)])
        one.live = [live(-60, "wrong clock"), live(-1, "now")]
        XCTAssertEqual(allText(one), "now")
    }

    // MARK: The tools

    func testASearchFindsWordsWithoutAccentsAndGivesTheLinesAroundThem() {
        var one = recording("Shop", from: 60, to: 30)
        one.transcriptSegments = ["Hello", "The CAFÉ opens at nine", "Good", "Bye"].enumerated().map { TranscriptSegment(startTime: Double($0) * 10, endTime: Double($0) * 10 + 5, text: $1) }
        let found = AssistantLookups(sources: sources([one, recording(from: 200, to: 190)])).run("search_recordings", ["words": "cafe"])
        XCTAssertTrue(found.text.contains("opens at nine") && found.text.contains("Hello") && found.text.contains("Good"))
        XCTAssertFalse(found.text.contains("We like tea"))
        XCTAssertEqual(found.sources.map(\.id), [one.id.uuidString])
    }

    func testTimesLimitASearch() {
        let zone = TimeZone(identifier: "UTC")! // now is 2027-01-15T08:00
        let lookups = AssistantLookups(sources: sources([recording("Early", from: 300, to: 290), recording("Late", from: 60, to: 50)]), zone: zone)
        XCTAssertEqual(lookups.run("search_recordings", [:]).sources.map(\.title), ["Late", "Early"])
        XCTAssertEqual(lookups.run("search_recordings", ["from": "2027-01-15T06:00"]).sources.map(\.title), ["Late"])
        XCTAssertEqual(lookups.run("search_recordings", ["to": "2027-01-15T06:00"]).sources.map(\.title), ["Early"])
    }

    func testALongRecordingComesInPiecesAndNothingIsLost() throws {
        var one = recording(from: 600, to: 300)
        one.transcriptSegments = (0..<400).map { TranscriptSegment(startTime: Double($0) * 10, endTime: Double($0) * 10 + 5, text: "Line \($0). " + String(repeating: "x", count: 60)) }
        let lookups = AssistantLookups(sources: sources([one]), zone: TimeZone(identifier: "UTC")!, room: 10_000)
        var from: JSONValue?, seen: Set<String> = [], rounds = 0
        repeat {
            var arguments: [String: JSONValue] = ["id": .string(one.id.uuidString)]
            arguments["from"] = from
            let text = lookups.run("read_recording", .object(arguments)).text
            XCTAssertLessThanOrEqual(text.count, 12_000)
            let value = try XCTUnwrap(JSONValue(parsing: text)["recordings"]?.array?.first)
            seen.formUnion((value["lines"]?.array ?? []).compactMap(\.string).flatMap { $0.matches(of: /Line \d+\./).map { String($0.output) } })
            from = value["goes_on_from"]
            rounds += 1
        } while from != nil && rounds < 20
        XCTAssertEqual(seen.count, 400)
    }

    func testAResultIsNeverLongerThanTheLoopTakes() {
        var one = recording(from: 600, to: 300)
        one.transcriptSegments = (0..<14_000).map { TranscriptSegment(startTime: Double($0), endTime: Double($0) + 1, text: String(repeating: $0 % 2 == 0 ? "tea " : "\"\\ tea ", count: 9)) }
        let lookups = AssistantLookups(sources: sources([one, recording(from: 60, to: 30, words: String(repeating: "tea \"\\", count: 9_000))]))
        for (name, arguments) in [("read_recording", ["id": .string(one.id.uuidString)]), ("search_recordings", ["words": "tea"]), ("search_recordings", [:])] as [(String, JSONValue)] {
            XCTAssertLessThanOrEqual(lookups.run(name, arguments).text.count, AssistantLookups.longest, name)
        }
    }

    func testLiveTextGivesTheLastMinutes() {
        var one = sources([])
        XCTAssertEqual(AssistantLookups(sources: one).run("live_text", [:]).text, "There is no live text now.")
        one.live = [live(20, "old words"), live(2, "new words")]
        let found = AssistantLookups(sources: one).run("live_text", ["minutes": 5])
        XCTAssertTrue(found.text.contains("new words"))
        XCTAssertFalse(found.text.contains("old words"))
        XCTAssertEqual(found.sources.first?.isDraft, true)
    }

    func testAPrivateRecordingCannotBeReadByItsID() {
        let one = recording(from: 60, to: 30, isPrivate: true)
        XCTAssertEqual(AssistantLookups(sources: sources([one])).run("read_recording", ["id": .string(one.id.uuidString)]).text, "There is no such recording, or it may not be read. You can look only in recordings of the last 48 hours. For an older one, the person can change the setting “How far back”, or use “Ask about this recording” on its page.")
    }

    // MARK: How far back

    private let day: Double = 24 * 60
    private func far(_ library: [LibraryRecording], _ reach: AssistantReach = .month, since: Double? = 90 * 24 * 60, trusted: Double? = nil) -> AssistantSources {
        var all = sources(library)
        (all.access, all.knownSince, all.trusted) = (.recordings(reach), since.map(ago), trusted.map(ago))
        return all
    }

    func testEachChoiceOpensItsTimeAndNoMore() {
        let all = [1, 3, 8, 40].map { recording("\(Int($0))", from: $0 * day, to: $0 * day - 10) }
        for (reach, titles) in [(.twoDays, ["1"]), (.week, ["1", "3"]), (.month, ["1", "3", "8"]), (.everything, ["1", "3", "8", "40"])] as [(AssistantReach, [String])] {
            let one = far(all, reach), used = AssistantLookups(sources: far(all, .everything)).run("search_recordings", [:]).sources
            XCTAssertEqual(one.documents()?.map(\.title), titles)
            XCTAssertEqual(used.filter { one.allows([$0]) }.map(\.title), titles, "what went out before")
        }
        var nothing = far(all)
        nothing.access = .nothing
        XCTAssertEqual(nothing.documents(), [])
        XCTAssertFalse(nothing.allows(AssistantLookups(sources: far(all)).run("search_recordings", [:]).sources))
        XCTAssertEqual(AssistantLookups.specs(for: .nothing), [])
    }

    func testThePrivateRulesAreTheSameInTheWholeTime() {
        let old = 20 * day, long = recording("Secret plan", from: old, to: old - 30), note = recording("Note", from: old, to: old - 29, isPrivate: true, source: .imported)
        XCTAssertEqual(far([long, note], .everything).documents(), [])
        XCTAssertEqual(far([long], .everything).documents()?.count, 1)
        for state in [ChangeQueue.Item.State.waiting, .done, .refused] {
            var marked = far([long], .everything)
            marked.changes = [change(.privateMark(true, on: long), long, state)]
            XCTAssertEqual(marked.documents(), [])
        }
    }

    /// Two devices recorded a talk 20 days ago. One recording was private and was deleted, and the text of the other one is still there.
    @MainActor func testAPrivateRecordingThatWasDeletedClosesItsTimeForEver() {
        let old = 20 * day, other = recording("Other", from: old, to: old - 30, source: .imported), secret = recording("Secret", from: old, to: old - 30, isPrivate: true)
        let seen = SeenRecordings()
        seen.look(at: far([other, secret]))
        seen.look(at: far([other]))
        var later = far([other])
        later.seen = seen.rows
        XCTAssertEqual(later.documents(), [])
        later.seen = []
        XCTAssertEqual(later.documents()?.count, 1) // so the row is the reason
    }

    @MainActor func testAPartOfAPrivateRecordingThatIsDeletedStaysPrivateForOtherDevices() {
        let old = 20 * day, other = recording("Other", from: old - 20, to: old - 30, source: .imported), secret = recording("Secret", from: old, to: old - 30, isPrivate: true)
        var short = secret
        short.endedAt = ago(old - 15)
        let seen = SeenRecordings()
        seen.look(at: far([other, secret]))
        seen.look(at: far([other, short]))
        var later = far([other, short])
        later.seen = seen.rows
        XCTAssertEqual(later.documents(), [])
    }

    /// The private note stops, and the talk goes on in the text of the Pendant. After its drafts are gone, that talk is no secret.
    @MainActor func testTheTalkAfterAPrivateNoteIsNotClosedForEver() {
        let note = recording("Note", from: 60, to: 55, isPrivate: true, source: .imported), talk = recording("Talk", from: 54, to: 10)
        let seen = SeenRecordings()
        var first = far([note])
        first.live = stride(from: 55.0, to: 10, by: -1).map { live($0) }
        seen.look(at: first)
        XCTAssertEqual(first.documents(), []) // while the Mac has no text of it, nobody knows
        for library in [[note, talk], [talk]] {
            var later = far(library)
            later.seen = seen.rows
            seen.look(at: later)
            later.seen = seen.rows
            XCTAssertEqual(later.documents()?.map(\.title), ["Talk"])
        }
    }

    /// 60 to 30 is cut to 60 to 50. A short private note is in the middle of the deleted part.
    @MainActor func testOneRecordingInADeletedPartDoesNotOpenAllOfIt() {
        let old = 20 * day, secret = recording("Secret", from: old, to: old - 30, isPrivate: true), note = recording("Note", from: old - 15, to: old - 18, isPrivate: true, source: .imported)
        var short = secret
        short.endedAt = ago(old - 10)
        let others = [(11.0, 13.0), (15.5, 17.0), (20.0, 25.0)].map { recording("Other", from: old - $0.0, to: old - $0.1, source: .imported) }
        let seen = SeenRecordings()
        seen.look(at: far([secret, note]))
        seen.look(at: far([short, note]))
        for other in others {
            var later = far([short, note, other])
            later.seen = seen.rows
            XCTAssertEqual(later.documents(), [])
        }
        XCTAssertEqual(seen.rows.count, 4)
    }

    @MainActor func testAnOldRecordingWithoutItsMarkIsOpenAgainAlsoAfterItsDeletion() {
        let old = 20 * day, other = recording("Other", from: old, to: old - 30, source: .imported), secret = recording("Secret", from: old, to: old - 30, isPrivate: true)
        var open = secret
        open.setPrivate(false)
        let seen = SeenRecordings()
        for library in [[other, secret], [other, open], [other]] {
            var step = far(library)
            step.seen = seen.rows
            seen.look(at: step)
        }
        var later = far([other])
        later.seen = seen.rows
        XCTAssertEqual(later.documents()?.count, 1)
    }

    /// The iPhone got no library for days: a mark and a deletion in that time are unknown.
    @MainActor func testALongTimeWithoutALibraryIsUnknown() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: file) }
        func look(_ days: Double, _ seen: SeenRecordings) {
            var one = sources([])
            (one.now, one.libraryCame) = (now.addingTimeInterval(days * 86_400), now.addingTimeInterval(days * 86_400))
            seen.look(at: one)
        }
        let seen = SeenRecordings()
        seen.open(file: file, now: now)
        for days in stride(from: 0.0, through: 10, by: 1) { look(days, seen) }
        XCTAssertEqual(seen.since, ago(2 * day))
        // Also over a new start of the app.
        let again = SeenRecordings()
        again.open(file: file, now: now.addingTimeInterval(15 * 86_400))
        XCTAssertEqual(again.since, ago(2 * day))
        look(15, again)
        XCTAssertEqual(again.since, now.addingTimeInterval(13 * 86_400))
        let last = SeenRecordings()
        last.open(file: file)
        XCTAssertEqual(last.since, again.since)
    }

    func testATimeThatThisIPhoneDoesNotKnowIsClosedUntilThePersonOpensIt() {
        let old = recording("Old", from: 20 * day, to: 20 * day - 10), new = recording("New", from: 5 * day, to: 5 * day - 10)
        XCTAssertEqual(far([old, new], since: nil).documents(), [])
        XCTAssertEqual(far([old, new], since: 10 * day).documents()?.map(\.title), ["New"])
        let open = far([old, new], since: 10 * day, trusted: 10 * day), used = AssistantLookups(sources: open).run("search_recordings", [:]).sources
        XCTAssertEqual(open.documents()?.map(\.title), ["New", "Old"])
        XCTAssertTrue(open.allows(used))
        // The list was lost later. The yes was for the other gap.
        let lost = far([old, new], since: 1 * day, trusted: 10 * day)
        XCTAssertEqual(lost.documents(), [])
        XCTAssertFalse(lost.allows(used))
    }

    func testDraftsAndLiveTextStayAt48Hours() {
        var one = far([recording("Waits", from: 3 * day, to: 3 * day - 10, words: nil)], .everything)
        one.texts = [text([line(3 * day - 1, "old draft")])]
        one.live = [live(3 * day, "old live")]
        one.local = [local(3 * day + 60, 3 * day + 50)]
        one.sounds = [.init(recording: SoundRecording(id: UUID(), start: ago(3 * day), end: ago(3 * day - 1), audio: 60, isClosed: true, damaged: 0), device: "Glasses", lines: [line(3 * day, "old note")])]
        XCTAssertEqual(allText(one), "")
        XCTAssertFalse(one.allows([.init(id: "live", title: "", start: ago(3 * day), end: ago(3 * day - 1), isDraft: true)]))
    }

    @MainActor func testTheListOfTimesKnowsSinceWhenItIsComplete() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: file) }
        func opened(_ now: Date) -> SeenRecordings { let one = SeenRecordings(); one.open(file: file, now: now); return one }
        // No list yet, and then a list of the first version: it dropped each time after 72 hours.
        XCTAssertEqual(opened(now).since, ago(2 * day))
        try JSONEncoder().encode([SeenRecordings.Row(id: UUID(), start: ago(60), end: ago(30), isPrivate: true, isPendant: true)]).write(to: file)
        let first = opened(now)
        XCTAssertEqual(first.since, ago(2 * day))
        XCTAssertEqual(first.rows.count, 1)
        first.look(at: sources([]))
        // The date stays with the list, and private times do too.
        let later = opened(now.addingTimeInterval(90 * 86_400))
        XCTAssertEqual(later.since, ago(2 * day))
        var then = sources([])
        then.now = now.addingTimeInterval(90 * 86_400)
        later.look(at: then)
        XCTAssertEqual(later.rows.count, 1)
        try Data("{".utf8).write(to: file)
        XCTAssertEqual(opened(now).since, now)
    }

    // MARK: One attached recording

    func testAnAttachedRecordingIsTheOnlyOne() {
        let old = recording("Old", from: 200 * day, to: 200 * day - 30), new = recording("New", from: 60, to: 30)
        var one = sources([old, new])
        (one.live, one.texts, one.local) = ([live(5)], [text([line(10)])], [local(11, 9)])
        let others = AssistantLookups(sources: one).run("search_recordings", [:]).sources
        one.access = .one(old.id)
        XCTAssertEqual(one.documents()?.map(\.title), ["Old"]) // also without a list of the times
        let used = AssistantLookups(sources: one).run("read_recording", ["id": .string(old.id.uuidString)]).sources
        XCTAssertTrue(one.allows(used))
        XCTAssertEqual(others.count, 3)
        for other in others { XCTAssertFalse(one.allows([other]), other.title) }
        XCTAssertTrue(AssistantLookups(sources: one).run("read_recording", ["id": .string(new.id.uuidString)]).sources.isEmpty)
        XCTAssertFalse(AssistantLookups.specs(for: one.access).contains { $0.name == "live_text" })
        one.access = .recordings(.twoDays)
        XCTAssertFalse(one.allows(used))
    }

    func testAnAttachedRecordingIsNeverPrivate() {
        let old = recording("Old", from: 200 * day, to: 200 * day - 30, isPrivate: true)
        var one = sources([old])
        one.access = .one(old.id)
        XCTAssertEqual(one.documents(), [])
        // The other device has the mark.
        let open = recording("Open", from: 200 * day, to: 200 * day - 30, source: .imported)
        one = sources([old, open])
        one.access = .one(open.id)
        XCTAssertEqual(one.documents(), [])
        one = sources(nil)
        one.access = .one(open.id)
        XCTAssertNil(one.documents())
    }

    func testAnAttachedPersonalNoteWithADraft() {
        let id = UUID()
        var one = sources([])
        one.sounds = [.init(recording: SoundRecording(id: id, start: ago(60), end: ago(59), audio: 60, isClosed: true, damaged: 0), device: "Glasses", lines: [line(60, "my note")]),
                      .init(recording: SoundRecording(id: UUID(), start: ago(50), end: ago(49), audio: 60, isClosed: true, damaged: 0), device: "Glasses", lines: [line(50, "another note")])]
        one.access = .one(id)
        XCTAssertEqual(allText(one), "my note")
    }

    // MARK: Long recordings

    /// About 163,000 characters in three hours, as a real meeting.
    private func meeting(_ lines: Int = 2_100) -> LibraryRecording {
        var one = recording("Meeting", from: 300, to: 120)
        one.transcriptSegments = (0..<lines).map { TranscriptSegment(startTime: Double($0) * 5, endTime: Double($0) * 5 + 4, text: "Mark\($0). " + String(repeating: "word ", count: 14), speaker: "Speaker \($0 % 7 / 3)") }
        return one
    }

    func testAWholeMeetingComesInOneResult() {
        let one = meeting(), found = AssistantLookups(sources: sources([one])).run("read_recording", ["id": .string(one.id.uuidString)])
        XCTAssertGreaterThan(one.transcriptSegments.reduce(0) { $0 + $1.text.count }, 160_000)
        XCTAssertTrue((0..<2_100).allSatisfy { found.text.contains("Mark\($0).") })
        XCTAssertNil(found.reading?.next)
        XCTAssertNil(AssistantLookups.unread([found.reading!]))
        XCTAssertLessThan(found.text.count, 200_000)
        XCTAssertFalse(found.text.contains("goes_on_from"))
    }

    func testWhatWasNotReadIsNamed() throws {
        let one = meeting(9_000), lookups = AssistantLookups(sources: sources([one])), id = JSONValue.string(one.id.uuidString)
        let first = lookups.run("read_recording", ["id": id]), next = try XCTUnwrap(JSONValue(parsing: first.text)["recordings"]?.array?.first?["goes_on_from"])
        XCTAssertTrue(first.text.contains("only a part"))
        let a = try XCTUnwrap(first.reading), c = try XCTUnwrap(lookups.run("read_recording", ["id": id, "from": .string("2099-01-01T00:00")]).text)
        XCTAssertTrue(c.contains("no text after"))
        XCTAssertNotNil(AssistantLookups.unread([a]))
        // The end alone leaves a hole in the middle.
        var end = a
        (end.start, end.next) = (a.ends.addingTimeInterval(-60), nil)
        XCTAssertNotNil(AssistantLookups.unread([a, end]))
        let b = try XCTUnwrap(lookups.run("read_recording", ["id": id, "from": next]).reading)
        XCTAssertLessThanOrEqual(b.start, try XCTUnwrap(a.next))
        var last = b
        last.next = nil
        XCTAssertNil(AssistantLookups.unread([last, a]))
    }

    /// A meeting with a private note in it must not look complete.
    func testAPartWithoutTextIsNamed() {
        let long = long(), note = recording("Note", from: 48, to: 44, isPrivate: true, source: .imported)
        func read(_ library: [LibraryRecording]) -> AssistantLookups.Found { AssistantLookups(sources: sources(library)).run("read_recording", ["id": .string(long.id.uuidString)]) }
        XCTAssertNil(AssistantLookups.unread([read([long]).reading!]))
        XCTAssertFalse(read([long]).text.contains("\"missing\""))
        XCTAssertNotNil(AssistantLookups.unread([read([long, note]).reading!]))
        XCTAssertTrue(read([long, note]).text.contains("\"missing\""))
    }

    func testALineThatWasCutIsNotRead() {
        var one = recording("One", from: 60, to: 50)
        one.transcriptSegments = [TranscriptSegment(startTime: 0, endTime: 5, text: String(repeating: "tea ", count: 2_000))]
        let found = AssistantLookups(sources: sources([one]), room: 3_000).run("read_recording", ["id": .string(one.id.uuidString)])
        XCTAssertNotNil(AssistantLookups.unread([found.reading!]))
        XCTAssertTrue(found.text.contains("only a part"))
    }

    func testAFullSessionSaysSo() {
        let one = meeting(), found = AssistantLookups(sources: sources([one]), room: 500).run("read_recording", ["id": .string(one.id.uuidString)])
        XCTAssertEqual(found.text, AssistantLookups.full)
        XCTAssertTrue(found.sources.isEmpty)
    }

    /// Joined lines are for the AI only. Two sides of a private time never become one.
    func testJoinedLinesNeverCrossAPrivateTime() {
        var long = recording("Long", from: 60, to: 50)
        long.transcriptSegments = [0, 6, 24, 30].map { TranscriptSegment(startTime: $0, endTime: $0 + 5, text: "tea\(Int($0))", speaker: "Speaker 1") }
        let note = recording("Note", from: 60 - 14 / 60, to: 60 - 20 / 60, isPrivate: true, source: .imported)
        let one = sources([long, note]), found = AssistantLookups(sources: one).run("read_recording", ["id": .string(long.id.uuidString)])
        XCTAssertTrue(found.text.contains("tea0 tea6\"") && found.text.contains("tea24 tea30\""), found.text)
        XCTAssertEqual(found.sources.count, 2)
        XCTAssertTrue(one.allows(found.sources))
    }

    // MARK: The text for the person

    func testPrivateRecordingCannotExportFinalOrDraftText() {
        var one = recording(from: 60, to: 30)
        one.setPrivate(true)
        XCTAssertNil(QuickShare.text(of: one, drafts: [line(50)]))
        one.transcriptSegments = []
        XCTAssertNil(QuickShare.text(of: one, drafts: [line(50)]))
    }

    func testTheTextOfARecordingKeepsTheMarkOfItsDraft() {
        let one = recording(from: 60, to: 30), waits = recording(from: 60, to: 30, words: nil), utc = { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "UTC")!; return c }()
        XCTAssertEqual(QuickShare.text(of: one, drafts: [], calendar: utc), "Tea\nFriday 15 January 2027\n\n07:00 Asha: We like tea")
        XCTAssertNil(QuickShare.text(of: waits, drafts: []))
        XCTAssertTrue(QuickShare.text(of: waits, drafts: [line(50)])!.hasPrefix(QuickShare.mark))
        let both = QuickShare.text(of: one, drafts: [line(50)], calendar: utc)!
        XCTAssertLessThan(both.range(of: "We like tea")!.lowerBound, both.range(of: QuickShare.mark)!.lowerBound)
        XCTAssertLessThan(both.range(of: QuickShare.mark)!.lowerBound, both.range(of: "tea draft")!.lowerBound)
    }
}
