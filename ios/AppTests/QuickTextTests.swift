import Domain
import PendantKit
import XCTest
@testable import Pendant

/// Draft texts: the mark, the files, the times, and which recording they belong to.
final class QuickTextTests: XCTestCase {
    private var made: MadeUpPages!
    private let start = Date(timeIntervalSince1970: 1_800_000_000) // Friday 15 January 2027, 08:00 UTC
    private let recognizer = LiveRecognizer(locale: "mul-IN", languages: ["en", "hi"])
    override func setUpWithError() throws { made = try MadeUpPages() }

    private func at(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }
    private func line(_ from: TimeInterval, _ to: TimeInterval, _ text: String = "words") -> QuickText.Line { .init(id: UUID(), start: at(from), end: at(to), text: text) }
    private func page(_ index: Int) -> PendantPageIdentity { PendantPageIdentity(deviceID: "test-pendant-id", sessionID: "1", runID: "2", sequence: index, pageIndex: index) }
    private func text(_ pages: Range<Int>, from: TimeInterval, to: TimeInterval, _ lines: [QuickText.Line]) -> QuickText {
        QuickText(id: PageName.text(for: page(pages.lowerBound)), pages: pages.map(page), start: at(from), through: at(to), language: "mul-IN", madeAt: start, lines: lines)
    }

    // MARK: The mark

    func testAllTextThatGoesOutBeginsWithTheMark() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        XCTAssertNil(QuickShare.text([], calendar: calendar))
        XCTAssertEqual(QuickShare.text([line(0, 2, "We can send it")], calendar: calendar), """
        DRAFT: made on iPhone, not checked. The final text comes from the Mac.
        Friday 15 January 2027

        08:00 We can send it
        """)
        XCTAssertEqual(QuickShare.text([line(0, 2, "One"), line(60, 62, "Two")], calendar: calendar)?.components(separatedBy: "\n").suffix(2), ["08:00 One", "08:01 Two"])
    }

    // MARK: The files

    func testAFileSurvivesANewStartAndADamagedOneIsDeleted() throws {
        let folder = made.file("quick"), one = text(0..<3, from: 0, to: 4.5, [line(0, 2)])
        try QuickTextFiles(folder: folder).save(one)
        try Data("{".utf8).write(to: folder.appendingPathComponent("damaged.json"))
        XCTAssertEqual(QuickTextFiles(folder: folder).load(), [one])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).count, 1)
        QuickTextFiles(folder: folder).remove(one.id)
        XCTAssertEqual(QuickTextFiles(folder: folder).load(), [])
    }

    // MARK: Times and lines

    private func fill(_ indexes: Range<Int>, from offset: TimeInterval) throws {
        for (place, index) in indexes.enumerated() { _ = try made.page(index, data: MadeUpPage.data(at: at(offset + Double(place) * 1.5)), at: 0) }
    }

    func testTheSoundKnowsTheClockOfEachPage() throws {
        try fill(0..<4, from: 0)
        try fill(4..<8, from: 66) // a gap of one minute
        let sound = try QuickSound.make((0..<8).map(page), from: made.ledger, in: made.file("sound"), free: nil)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sound.file.path))
        XCTAssertEqual(sound.seconds, 12, accuracy: 0.01)
        XCTAssertEqual(sound.anchors.map(\.wallTime), (0..<4).map { at(Double($0) * 1.5) } + (0..<4).map { at(66 + Double($0) * 1.5) })
        XCTAssertEqual(sound.anchors.map(\.audioOffset), (0..<8).map { Double($0) * 1.5 })
        XCTAssertThrowsError(try QuickSound.make((0..<8).map(page), from: made.ledger, in: made.file("sound"), free: LocalRecordings.spaceForPages))
    }

    private func piece(_ words: [(String, TimeInterval, TimeInterval)]) -> LivePiece {
        LivePiece(recognizer: recognizer, words: words.map { LiveWord(text: $0.0, start: $0.1, end: $0.2, confidence: 0.9) }, end: words.last?.2 ?? 0, isFinal: true)
    }

    func testALineEndsWhereTheClockJumpsAndHasTheTimeOfItsOwnPage() {
        // 6 seconds of sound, then a gap of 60 seconds. After 6 more seconds, the clock was set back by 100 seconds.
        let anchors = [ClockAnchor(audioOffset: 0, wallTime: at(0)), ClockAnchor(audioOffset: 6, wallTime: at(66)), ClockAnchor(audioOffset: 12, wallTime: at(-28))]
        let lines = QuickLines.make([piece([("one", 1, 2), (" two", 5, 5.9), (" three", 6.1, 7), (" four", 12.5, 13)])], pauses: [], anchors: anchors, skip: nil)
        XCTAssertEqual(lines.map(\.text), ["one two", "three", "four"])
        for (line, time) in zip(lines, [1, 66.1, -27.5]) { XCTAssertEqual(line.start.timeIntervalSince(start), time, accuracy: 0.05) }
        XCTAssertTrue(lines.allSatisfy { $0.end >= $0.start })
    }

    func testAPauseEndsALine() {
        let anchors = [ClockAnchor(audioOffset: 0, wallTime: at(0))]
        let lines = QuickLines.make([piece([("one", 0, 1), (" two", 2, 3)])], pauses: [1.2..<1.7], anchors: anchors, skip: nil)
        XCTAssertEqual(lines.map(\.text), ["one", "two"])
        XCTAssertEqual(QuickLines.make([], pauses: [], anchors: [], skip: nil), [])
    }

    func testWordsOfALineThatIsThereAreLeftOut() {
        let anchors = [ClockAnchor(audioOffset: 0, wallTime: at(30)), ClockAnchor(audioOffset: 1.5, wallTime: at(31.5))]
        let lines = QuickLines.make([piece([("old", 0, 0.6), (" new", 0.8, 1.4), (" more", 1.5, 2)])], pauses: [], anchors: anchors, skip: at(30.7))
        XCTAssertEqual(lines.map(\.text), ["new more"])
    }

    // MARK: Parts

    private func times(_ count: Int) -> [PendantPageIdentity: Date] { Dictionary(uniqueKeysWithValues: (0..<count).map { (page($0), at(Double($0) * 1.5)) }) }

    func testTheLastLineIsMadeAgainWhenTheSoundGrows() throws {
        let all = (0..<100).map(page), lines = [line(0, 20), line(50.2, 74.5)]
        let next = try XCTUnwrap(QuickPart.next(text(0..<50, from: 0, to: 75, lines), all: all, times: times(100)))
        XCTAssertEqual(next.keep, [lines[0]])
        XCTAssertEqual(next.from, 33) // 49.5 to 51
        XCTAssertEqual(next.skip, lines[1].start)
        XCTAssertNil(QuickPart.next(text(0..<100, from: 0, to: 150, lines), all: all, times: times(100)), "all is done")
        XCTAssertNil(QuickPart.next(text(0..<100, from: 0, to: 150, lines), all: Array(all[..<60]), times: times(100)), "the Mac knows only the beginning")
    }

    func testAPartWithoutSpeechAtItsEndIsNotMadeAgain() throws {
        let lines = [line(0, 20)]
        let next = try XCTUnwrap(QuickPart.next(text(0..<50, from: 0, to: 75, lines), all: (0..<100).map(page), times: times(100)))
        XCTAssertEqual(next.keep, lines)
        XCTAssertEqual(next.from, 50)
        XCTAssertNil(next.skip)
    }

    func testAPageThatCameLateMakesTheTextAgain() throws {
        let next = try XCTUnwrap(QuickPart.next(text(1..<50, from: 1.5, to: 75, [line(2, 20)]), all: (0..<50).map(page), times: times(50)))
        XCTAssertEqual(next.keep, [])
        XCTAssertEqual(next.from, 0)
        XCTAssertEqual(try XCTUnwrap(QuickPart.next(nil, all: [page(0)], times: [:])).from, 0)
    }

    // MARK: Which recording

    private func recording(_ from: TimeInterval, _ to: TimeInterval, state: LibraryProcessingState = .captured, segments: Bool = false, through: TimeInterval? = nil) -> LibraryRecording {
        var one = LibraryRecording(title: "One", source: .pendant(deviceName: "Pendant"), startedAt: at(from), endedAt: at(to), processingState: state)
        one.clockAnchors = stride(from: 0, to: to - from, by: 1.5).map { ClockAnchor(audioOffset: $0, wallTime: at(from + $0)) }
        if segments { one.transcriptSegments = [TranscriptSegment(startTime: 0, endTime: 1, text: "final")] }
        one.transcribedThrough = through
        return one
    }

    func testTheTextOfTheMacReplacesTheDraft() {
        let lines = [line(1, 5), line(40, 45)], texts = [text(0..<40, from: 0, to: 60, lines)]
        XCTAssertEqual(QuickRules.shown(recording(0, 60), in: texts), .draft(lines, isFinal: false))
        XCTAssertEqual(QuickRules.shown(recording(0, 60, state: .processing), in: texts), .draft(lines, isFinal: false))
        XCTAssertEqual(QuickRules.shown(recording(0, 60, state: .failed), in: texts), .draft(lines, isFinal: true))
        XCTAssertEqual(QuickRules.shown(recording(0, 60, state: .ready), in: texts), .none, "no speech")
        XCTAssertEqual(QuickRules.shown(recording(0, 60, state: .ready, segments: true, through: 60), in: texts), .none)
        var left = recording(0, 60)
        left.skipTranscription = true
        XCTAssertEqual(QuickRules.shown(left, in: texts), .draft(lines, isFinal: true))
        var other = recording(0, 60)
        other.source = .macApplication(name: "Made up")
        XCTAssertEqual(QuickRules.shown(other, in: texts), .none)
    }

    func testTheRestOfARecordingThatGrewHasItsOwnDraft() {
        let lines = [line(1, 5), line(29, 31), line(40, 45)], texts = [text(0..<40, from: 0, to: 60, lines)]
        XCTAssertEqual(QuickRules.shown(recording(0, 60, segments: true, through: 30), in: texts), .rest([lines[2]], from: at(30)), "no draft line is in the text of the Mac")
        XCTAssertEqual(QuickRules.shown(recording(0, 60, segments: true), in: texts), .restWaits)
        XCTAssertEqual(QuickRules.shown(recording(0, 60, segments: true, through: 60), in: texts), .none, "the Mac makes the same text again")
        XCTAssertEqual(QuickRules.waits(recording(0, 60, segments: true, through: 30))?.start, at(30))
        XCTAssertNil(QuickRules.waits(recording(0, 60, state: .ready)))
    }

    func testOneDraftForTwoRecordingsAfterACutAndTwoForOneAfterAMerge() {
        let lines = [line(1, 5), line(40, 45)], whole = [text(0..<40, from: 0, to: 60, lines)]
        var first = recording(0, 30)
        for end in [30.0, 60] { // the end or the page times can be those of the whole
            first.endedAt = at(end)
            XCTAssertEqual(QuickRules.shown(first, in: whole), .draft([lines[0]], isFinal: false))
        }
        first = recording(0, 60)
        first.endedAt = at(30)
        XCTAssertEqual(QuickRules.shown(first, in: whole), .draft([lines[0]], isFinal: false))
        XCTAssertEqual(QuickRules.shown(recording(30, 60), in: whole), .draft([lines[1]], isFinal: false))
        let halves = [text(20..<40, from: 30, to: 60, [lines[1]]), text(0..<20, from: 0, to: 30, [lines[0]])]
        XCTAssertEqual(QuickRules.shown(recording(0, 60), in: halves), .draft(lines, isFinal: false), "in the order of the clock")
        XCTAssertTrue(QuickRules.isCovered(DateInterval(start: at(30), end: at(61.5)), by: whole))
        XCTAssertFalse(QuickRules.isCovered(DateInterval(start: at(0), end: at(90)), by: whole))
    }

    func testADraftGoesAwayOnlyWhenNothingNeedsIt() {
        let one = text(0..<40, from: 0, to: 60, [line(1, 5)])
        func isKept(_ recordings: [LibraryRecording], through page: Int?) -> Bool { !QuickRules.cleaned([one], recordings: recordings, imported: page.map { ["1/2": $0] } ?? [:]).isEmpty }
        XCTAssertTrue(isKept([], through: nil))
        XCTAssertTrue(isKept([recording(0, 60, state: .ready)], through: 38), "one page is not imported")
        XCTAssertTrue(isKept([recording(0, 60)], through: 39))
        XCTAssertTrue(isKept([recording(0, 60, state: .failed)], through: 39))
        XCTAssertTrue(isKept([recording(0, 60, segments: true, through: 30)], through: 39))
        XCTAssertFalse(isKept([recording(0, 60, state: .ready)], through: 39))
        XCTAssertFalse(isKept([recording(100, 160)], through: 39), "another recording")
    }

    func testADeletedRecordingTakesItsLines() {
        let lines = [line(1, 5), line(40, 45)], one = text(0..<40, from: 0, to: 60, lines)
        XCTAssertEqual(QuickRules.removing(DateInterval(start: at(0), end: at(61.5)), from: [one]), [])
        XCTAssertEqual(QuickRules.removing(DateInterval(start: at(0), end: at(30)), from: [one]).map(\.lines), [[lines[1]]])
    }

    func testANewDraftReplacesTheLinesOfOthersInItsTime() {
        let whole = text(0..<40, from: 0, to: 60, [line(1, 5), line(40, 45)]), half = text(20..<40, from: 30, to: 60, [line(41, 45, "new")])
        let all = QuickRules.adding(half, to: [whole])
        XCTAssertEqual(all.flatMap(\.lines).map(\.text).sorted(), ["new", "words"])
        XCTAssertEqual(QuickRules.adding(whole, to: [half]), [whole])
    }

    func testAClockThatWasSetBackIsNoCrash() {
        let odd = text(0..<4, from: 100, to: 10, [line(100, 101), line(9, 10)])
        XCTAssertFalse(QuickRules.isCovered(DateInterval(start: at(0), end: at(500)), by: [odd]))
        XCTAssertEqual(QuickRules.removing(odd.span, from: [odd]), [])
    }

    // MARK: A clock that was set back

    /// 60 seconds of sound. Then the clock goes back by 20 seconds, and 15 more seconds come: the clock ends at 55.
    private func setBack(segments: Bool = false, through: TimeInterval? = nil) throws -> LibraryRecording {
        try fill(0..<40, from: 0)
        try fill(40..<50, from: 40)
        var one = recording(0, 58.5, segments: segments, through: through) // the Mac keeps the latest time
        one.clockAnchors = (0..<50).map { index in
            let place = Double(index) * 1.5
            return ClockAnchor(audioOffset: place, wallTime: at(index < 40 ? place : place - 20))
        }
        one.pendantEncounterKey = page(0).stableKey
        return one
    }
    private func line(_ from: TimeInterval, page: TimeInterval, _ text: String) -> QuickText.Line { .init(id: UUID(), start: at(from), end: at(from + 1), text: text, page: at(page)) }

    func testAClockThatWasSetBackHidesNoSound() async throws {
        let one = try setBack()
        let found = await LocalRecordings().find(in: made.ledger, imported: [:])
        XCTAssertEqual(found.map(\.span), [DateInterval(start: at(0), end: at(60))])
        XCTAssertEqual(try XCTUnwrap(QuickRules.span(one)).end.timeIntervalSince(start), 60, accuracy: 0.01)
        let job = try XCTUnwrap(QuickJob(one, in: made.ledger), "all of the sound is on this iPhone")
        XCTAssertEqual(job.pages.count, 50)
        XCTAssertEqual(job.end.timeIntervalSince(start), 60, accuracy: 0.01)
    }

    func testALinePlaysFromItsOwnPageAfterTheClockWasSetBack() throws {
        let one = try setBack(), first = line(45.5, page: 45, "first"), second = line(45, page: 44.5, "second")
        XCTAssertEqual(QuickSound.place(of: first, in: one.clockAnchors), 45.5, accuracy: 0.01)
        XCTAssertEqual(QuickSound.place(of: second, in: one.clockAnchors), 65, accuracy: 0.01)
        XCTAssertEqual(QuickRules.place(of: first, in: one), 45.5, accuracy: 0.01)
        XCTAssertEqual(QuickRules.place(of: second, in: one), 65, accuracy: 0.01)
        XCTAssertEqual(QuickLines.make([piece([("one", 45.5, 46), (" two", 65, 65.5)])], pauses: [50..<51], anchors: one.clockAnchors, skip: nil).map(\.page), [at(45), at(44.5)])
    }

    func testTheRestAfterASetBackHasNoLineOfTheMacsPart() throws {
        let first = line(45.5, page: 45, "first"), middle = line(52, page: 51, "middle"), second = line(45, page: 44.5, "second")
        let texts = [text(0..<50, from: 0, to: 55, [first, middle, second])]
        XCTAssertEqual(QuickRules.lines(of: .recording(try setBack(segments: true, through: 60)), in: texts), [second])
        let one = try setBack(segments: true, through: 50)
        XCTAssertEqual(QuickRules.lines(of: .recording(one), in: texts), [second, middle], "the set-back is in the rest")
        XCTAssertEqual(QuickJob(one, in: made.ledger)?.pages.map(\.pageIndex), Array(33..<50))
    }

    func testTheLastLineIsMadeAgainFromItsOwnPage() throws {
        let anchors = try setBack().clockAnchors
        let times = Dictionary(uniqueKeysWithValues: anchors.enumerated().map { (page($0), $1.wallTime) })
        // The line begins at 57 and goes on over the set-back.
        let last = QuickText.Line(id: UUID(), start: at(57), end: at(55), text: "last", page: at(57))
        XCTAssertEqual(try XCTUnwrap(QuickPart.next(text(0..<50, from: 0, to: 55, [last]), all: (0..<60).map(page), times: times)).from, 38)
    }

    // MARK: Work that must not slow the copy or the screen

    func testALookThatIsNotNeededAnyMoreEnds() async throws {
        try fill(0..<40, from: 0)
        var one = recording(0, 60)
        one.pendantEncounterKey = page(0).stableKey
        let (recording, ledger) = (one, made.ledger)
        let look = Task.detached { () -> QuickJob? in
            while !Task.isCancelled { await Task.yield() }
            return QuickJob(recording, in: ledger)
        }
        look.cancel()
        let found = await look.value
        XCTAssertNil(found)
    }

    func testALargeLibraryIsNotReadForOnePage() {
        let anchors = (0..<5_000).map { ClockAnchor(audioOffset: Double($0) * 1.5, wallTime: at(-900_000 + Double($0) * 1.5)) }
        let old = (0..<400).map { _ in
            var one = recording(0, 1)
            (one.startedAt, one.endedAt, one.clockAnchors) = (at(-900_000), at(-892_500), anchors)
            return one
        }
        let mine = recording(100, 160), local = LocalRecording(id: "x", start: at(100), end: at(160), pages: [], audio: 60), begin = Date.now
        XCTAssertEqual(QuickRules.recording(of: local, in: old + [mine])?.id, mine.id)
        XCTAssertLessThan(-begin.timeIntervalSinceNow, 0.1)
    }

    // MARK: The player

    private func sound(_ pages: Int) throws -> URL {
        if pages > made.ledger.recordCount { try fill(made.ledger.recordCount..<pages, from: Double(made.ledger.recordCount) * 1.5) }
        return try LocalRecordings.export((0..<pages).map(page), from: made.ledger, to: made.file("sound-\(pages)"), free: nil)
    }

    @MainActor func testALineOfTheNewSoundPlaysFromItsPlace() async throws {
        let player = Player(), short = try sound(10), long = try sound(40)
        func until(_ length: TimeInterval) async { for _ in 0..<300 where abs(player.length - length) > 0.2 { try? await Task.sleep(for: .milliseconds(10)) } }
        player.play("x", version: "10", title: "One") { short }
        await until(15)
        player.pause()
        player.play("x", version: "40", title: "One", from: 45) { long }
        await until(60)
        XCTAssertEqual(player.length, 60, accuracy: 0.2)
        XCTAssertEqual(player.time, 45, accuracy: 2)
        player.pause()
        player.play("x", version: "50", title: "One") { short }
        XCTAssertEqual(player.length, 60, accuracy: 0.2, "Play without a place goes on")
        player.stop()
    }

    @MainActor func testTheSoundGoesOnUnderTheNameOfTheMac() async throws {
        let player = Player(), file = try sound(10)
        player.play("x", title: "One") { file }
        player.became("mac")
        XCTAssertTrue(player.isPlaying(from: "mac"))
        XCTAssertTrue(player.isPlaying(from: "x"))
        XCTAssertFalse(player.isPlaying(from: "other"))
        player.stop()
        XCTAssertFalse(player.isPlaying(from: "mac"))
        player.play("y", title: "Two") { file }
        XCTAssertFalse(player.isPlaying(from: "mac"))
        player.stop()
    }

    // MARK: The screens

    private func mapped(_ days: [LibraryDays.Day]) -> [String] { days.flatMap(\.rows).map(\.id) }

    func testTheSearchFindsDraftsAlsoInLocalRecordings() {
        let local = LocalRecording(id: "x", start: at(100), end: at(160), pages: [], audio: 60)
        let waiting = recording(0, 60), ready = recording(200, 260, state: .ready, segments: true, through: 60)
        let texts = [text(0..<40, from: 0, to: 60, [line(1, 5, "The café opens")]), text(60..<99, from: 100, to: 160, [line(101, 105, "Send the price")]), text(130..<170, from: 200, to: 260, [line(201, 205, "old price")])]
        func found(_ search: String) -> [String] { mapped(LibraryDays.days([waiting, ready], [local], texts: texts, search: search)) }
        XCTAssertEqual(found("price"), ["x"], "the text of the Mac replaced the other draft")
        XCTAssertEqual(found("cafe"), [waiting.id.uuidString])
        XCTAssertEqual(found("price cafe"), [])
        XCTAssertEqual(found("").count, 3)
    }

    func testAPageThatIsOpenGoesOnWithTheRecordingOfTheMac() {
        let local = LocalRecording(id: "x", start: at(100), end: at(160), pages: [], audio: 60)
        let before = recording(0, 60), after = recording(130, 160), whole = recording(0, 160), other = recording(300, 360)
        XCTAssertEqual(QuickRules.recording(of: local, in: [other, after, before])?.id, after.id, "the Mac left out the beginning")
        XCTAssertEqual(QuickRules.recording(of: local, in: [after, whole])?.id, whole.id, "it has the start")
        XCTAssertNil(QuickRules.recording(of: local, in: [before, other]))
    }

    func testALinePlaysFromItsPlaceAfterACut() {
        let second = recording(30, 60)
        XCTAssertEqual(try XCTUnwrap(second.audioOffset(atWallClock: at(45), edge: .start)), 15, accuracy: 0.01)
        let anchors = [ClockAnchor(audioOffset: 0, wallTime: at(0)), ClockAnchor(audioOffset: 1.5, wallTime: at(1.5)), ClockAnchor(audioOffset: 3, wallTime: at(63))]
        XCTAssertEqual(QuickSound.place(of: at(2), in: anchors), 2, accuracy: 0.01)
        XCTAssertEqual(QuickSound.place(of: at(63.5), in: anchors), 3.5, accuracy: 0.01)
        XCTAssertEqual(QuickSound.place(of: at(-5), in: anchors), 0)
        XCTAssertEqual(QuickSound.place(of: at(5), in: []), 0)
    }

    func testOnlyThePagesThatWaitAreForTheDraft() throws {
        try fill(0..<40, from: 0)
        var one = recording(0, 60, segments: true, through: 30)
        one.pendantEncounterKey = page(0).stableKey
        XCTAssertEqual(QuickJob(one, in: made.ledger)?.pages.map(\.pageIndex), Array(20..<40))
        one.transcriptSegments = []
        XCTAssertEqual(QuickJob(one, in: made.ledger)?.pages.map(\.pageIndex), Array(0..<40))
        one.pendantEncounterKey = "unknown"
        XCTAssertNil(QuickJob(one, in: made.ledger), "the sound is not complete")
    }

    func testOnlyTheNewestPendantRecordingIsMadeByItself() {
        let local = LocalRecording(id: "x", start: at(100), end: at(160), pages: [page(1)], audio: 60)
        let waiting = recording(0, 60), failed = recording(200, 260, state: .failed), ready = recording(200, 260, state: .ready)
        var left = recording(200, 260), other = recording(300, 360)
        left.skipTranscription = true
        other.source = .macApplication(name: "Made up")
        XCTAssertEqual(QuickRules.newest([waiting], [local])?.id, "x")
        XCTAssertEqual(QuickRules.newest([other, waiting], [])?.id, waiting.id.uuidString)
        for one in [failed, ready, left] { XCTAssertNil(QuickRules.newest([one, waiting], [local])) }
    }

    func testAFailedTextIsNotCalledWork() {
        XCTAssertEqual(QuickRules.shown(recording(0, 60, state: .failed, segments: true), in: []), .none)
        XCTAssertEqual(QuickRules.shown(recording(0, 60, state: .processing, segments: true), in: []), .restWaits)
    }

    @MainActor func testTheDraftGoesWithItsRecording() async throws {
        var one = recording(0, 60)
        one.title = "One"
        try PhoneLink.encoder.encode(LibrarySnapshot(revision: "1", recordings: [one], importedPages: [:])).write(to: made.file(LibraryStore.libraryFile))
        let store = LibraryStore()
        var deleted: [UUID] = []
        store.deleted = { deleted.append($0.id) }
        store.open(folder: made.folder)
        for _ in 0..<250 where store.recordings.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNil(store.delete(try XCTUnwrap(store.recordings.first)))
        XCTAssertEqual(deleted, [one.id])
    }
}
