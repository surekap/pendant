import Foundation
import XCTest
@testable import Domain

final class DomainTests: XCTestCase {
    func testCollapsingHallucinatedRepeatsCollapsesLongRunsOnly() {
        let looped = (0..<10).map { TranscriptSegment(startTime: TimeInterval($0) * 2, endTime: TimeInterval($0) * 2 + 2, text: "I'll take a little bit of that in a minute.") }
        let collapsed = looped.collapsingHallucinatedRepeats()
        XCTAssertEqual(collapsed.count, 1)
        XCTAssertEqual(collapsed[0].startTime, 0)
        XCTAssertEqual(collapsed[0].endTime, 20)
        XCTAssertEqual(collapsed[0].text, looped[0].text)

        // Two consecutive repeats (e.g. someone actually repeating themselves once)
        // is under the threshold and must be left alone.
        let notLooped = [
            TranscriptSegment(startTime: 0, endTime: 2, text: "Okay."),
            TranscriptSegment(startTime: 2, endTime: 4, text: "Okay."),
            TranscriptSegment(startTime: 4, endTime: 6, text: "Let's go.")
        ]
        XCTAssertEqual(notLooped.collapsingHallucinatedRepeats(), notLooped)
    }

    func testDroppingWrongScriptGibberishFollowsTheRecordingLanguage() {
        let segments = [
            TranscriptSegment(startTime: 0, endTime: 2, text: "වවවවවවවවවවව"),
            TranscriptSegment(startTime: 2, endTime: 4, text: "Öppna dörren, tack."),
            TranscriptSegment(startTime: 4, endTime: 6, text: "Привет, как дела?"),
            TranscriptSegment(startTime: 6, endTime: 8, text: "")
        ]
        XCTAssertEqual(segments.droppingWrongScriptGibberish(language: "sv").map(\.text), ["Öppna dörren, tack.", ""])
        XCTAssertEqual(segments.droppingWrongScriptGibberish(language: "ru").map(\.text), ["Привет, как дела?", ""])
        XCTAssertEqual(segments.droppingWrongScriptGibberish(language: nil), segments, "unknown language: keep everything")
        XCTAssertEqual(segments.droppingWrongScriptGibberish(language: "si"), segments, "script not in the table: keep everything")
    }

    func testSpeakersAreAssignedByLargestOverlapAndNumberedByFirstAppearance() {
        let segments = [
            TranscriptSegment(startTime: 0, endTime: 4, text: "a"),
            TranscriptSegment(startTime: 4, endTime: 8, text: "b"),
            TranscriptSegment(startTime: 8, endTime: 12, text: "c"),
            TranscriptSegment(startTime: 20, endTime: 22, text: "d")
        ]
        let spans = [
            SpeakerSpan(id: "zeta", start: 0, end: 5),    // 4 s of "a", 1 s of "b"
            SpeakerSpan(id: "alpha", start: 5, end: 12)   // 3 s of "b", 4 s of "c"
        ]
        let labelled = segments.assigningSpeakers(spans)
        XCTAssertEqual(labelled.map(\.speaker), ["Speaker 1", "Speaker 2", "Speaker 2", nil])
        XCTAssertEqual(labelled.map(\.text), ["a", "b", "c", "d"])
    }

    func testHiddenLinesStayInTheTranscriptButLeaveExportAndPreview() throws {
        let kept = TranscriptSegment(startTime: 0, endTime: 2, text: "Hej Erik")
        let music = TranscriptSegment(startTime: 2, endTime: 4, text: "Det är en bra.")
        var recording = LibraryRecording(title: "T", source: .systemAudio, transcriptSegments: [kept, music])
        recording.hiddenSegmentIDs = [music.id]
        XCTAssertEqual(recording.visibleSegments, [kept])
        XCTAssertEqual(recording.transcriptSegments.count, 2)
        XCTAssertFalse(recording.markdown().contains("Det är en bra."))
        XCTAssertEqual(recording.semanticPreview, "Hej Erik")
        let decoded = try JSONDecoder().decode(LibraryRecording.self, from: JSONEncoder().encode(recording))
        XCTAssertEqual(decoded.hiddenSegmentIDs, [music.id])
    }

    func testCleanTextIsFoundSeparatelyFromTheSummaryAndExported() {
        let recording = LibraryRecording(
            title: "T", source: .systemAudio,
            generatedArtifacts: [
                LibraryGeneratedArtifact(kind: "summary · test", text: "Kort."),
                LibraryGeneratedArtifact(kind: "clean text · test", text: "Ren text.")
            ]
        )
        XCTAssertEqual(recording.latestSummary?.text, "Kort.")
        XCTAssertEqual(recording.latestCleanText?.text, "Ren text.")
        XCTAssertTrue(recording.markdown().contains("## Clean text\n\nRen text."))
    }

    func testStockSubtitleTextAndRepeatedSentencesAreDropped() {
        func line(_ text: String, _ t: Double) -> TranscriptSegment { TranscriptSegment(startTime: t, endTime: t + 2, text: text) }
        let lines = [
            line("Hej Erik", 0), line("Textning Stina Hedin www.btistudios.com", 2),
            line("Tack till elever och personal vid Kärnlösen.", 4),
            line("Det är en bra.", 6), line("Ja precis.", 8), line("Det är en bra.", 10),
            line("Ja precis.", 12), line("Ja precis.", 14), line("Det är en bra.", 16),
            line("Jag tittade på getloamy.com igår", 18)
        ]
        XCTAssertEqual(lines.droppingKnownHallucinations().map(\.text),
                       ["Hej Erik", "Ja precis.", "Ja precis.", "Ja precis.", "Jag tittade på getloamy.com igår"])
    }

    func testLongUnvoicedRunsAreDroppedButIsolatedShortLinesAreKept() {
        let junk = [
            TranscriptSegment(startTime: 0, endTime: 30, text: "Tack till elever och personal."),
            TranscriptSegment(startTime: 30, endTime: 60, text: "Det är en bra.")
        ]
        let real = TranscriptSegment(startTime: 330, endTime: 340, text: "Hej Erik")
        let shortMiss = TranscriptSegment(startTime: 345, endTime: 346, text: "Ja.")
        let spans = [SpeakerSpan(id: "a", start: 331, end: 339), SpeakerSpan(id: "a", start: 350, end: 360)]
        XCTAssertEqual((junk + [real, shortMiss]).droppingUnvoiced(spans), [real, shortMiss])
        XCTAssertEqual(junk.droppingUnvoiced(spans), junk, "never remove everything")
    }

    func testWordsAreGroupedIntoLinesAtSentenceEndsAndPauses() {
        func word(_ text: String, _ start: Double) -> TimedWord { TimedWord(word: text, start: start, end: start + 0.4) }
        let words = [word("Hej", 0), word("där.", 0.5), word("Hur", 1.0), word("mår", 1.5), word("du", 5.0), word("idag?", 5.5)]
        let lines = TranscriptSegment.segments(fromWords: words)
        XCTAssertEqual(lines.map(\.text), ["Hej där.", "Hur mår", "du idag?"], "a full stop ends a line, and so does a pause over a second")
        XCTAssertEqual(lines[2].startTime, 5.0)
        XCTAssertEqual(lines[2].endTime, 5.9, accuracy: 0.001)
        XCTAssertEqual(TranscriptSegment.segments(fromWords: []), [])
    }

    func testRecordingDurationNeverBecomesNegative() {
        let start = Date(timeIntervalSince1970: 1_000)
        let recording = Recording(
            title: "Clock correction",
            source: .systemAudio,
            startedAt: start,
            endedAt: start.addingTimeInterval(-10),
            status: .ready
        )

        XCTAssertEqual(recording.duration, 0)
    }

    /// The Pendant sends pages without sound after the speech. A test of 6 seconds showed as 1 h 40 min.
    func testLengthOfALibraryRecordingEndsAtItsLastSound() {
        let start = Date(timeIntervalSince1970: 1_798_315_104)
        func recording(end: TimeInterval?, sounds: [TimeInterval]) -> LibraryRecording {
            LibraryRecording(title: "Pendant recording", source: .pendant(deviceName: "Pendant"), startedAt: start,
                             endedAt: end.map(start.addingTimeInterval),
                             clockAnchors: sounds.enumerated().map { ClockAnchor(audioOffset: Double($0.offset) * 1.5, wallTime: start.addingTimeInterval($0.element)) })
        }
        let test = recording(end: 5_991, sounds: [0, 2.5, 4, 5.5, 7])
        XCTAssertEqual(test.duration, 7)
        XCTAssertEqual(test.endedAt, start.addingTimeInterval(5_991), "the stored end names the pages, so it stays")
        XCTAssertEqual(recording(end: 16_631, sounds: [0, 9_000, 16_630]).duration, 16_630, "pauses between sounds count")
        XCTAssertEqual(recording(end: 60, sounds: [0, 30, 90]).duration, 60, "the first part of a cut keeps its own end")
        XCTAssertEqual(recording(end: 60, sounds: []).duration, 60, "without page times the stored end is used")
        XCTAssertEqual(recording(end: 60, sounds: [-5]).duration, 0)
        XCTAssertNil(recording(end: nil, sounds: [0, 7]).duration)
        XCTAssertEqual(LibrarySortOrder.longest.sort([test, recording(end: 60, sounds: [])]).first?.duration, 60)
    }

    func testTranscriptSegmentNormalizesInvalidBounds() {
        let segment = TranscriptSegment(startTime: -4, endTime: -10, text: "Hello")

        XCTAssertEqual(segment.startTime, 0)
        XCTAssertEqual(segment.endTime, 0)
        XCTAssertEqual(segment.duration, 0)
    }

    func testTranscriptSegmentNormalizesDecodedBounds() throws {
        let json = #"{"id":"00000000-0000-0000-0000-000000000001","startTime":-5,"endTime":-8,"text":"Recovered"}"#
        let segment = try JSONDecoder().decode(TranscriptSegment.self, from: Data(json.utf8))
        XCTAssertEqual(segment.startTime, 0)
        XCTAssertEqual(segment.endTime, 0)
    }

    func testJobProgressIsClampedAndTerminalJobsDoNotRestart() {
        let timestamp = Date(timeIntervalSince1970: 100)
        var job = ProcessingJob(kind: .transcription, progress: -1, createdAt: timestamp)
        XCTAssertEqual(job.progress, 0)

        job.updateProgress(1.4, at: timestamp.addingTimeInterval(2))
        XCTAssertEqual(job.progress, 1)
        XCTAssertEqual(job.state, .running)

        job.state = .succeeded
        job.updateProgress(0.2)
        XCTAssertEqual(job.progress, 1)
        XCTAssertEqual(job.state, .succeeded)
    }

    func testJobClampsDecodedProgressAndAttempts() throws {
        let json = #"{"id":"00000000-0000-0000-0000-000000000002","kind":"transcription","state":"queued","progress":4,"attempts":-2,"createdAt":0,"updatedAt":0}"#
        let job = try JSONDecoder().decode(ProcessingJob.self, from: Data(json.utf8))
        XCTAssertEqual(job.progress, 1)
        XCTAssertEqual(job.attempts, 0)
    }

    func testRetryClearsFailureAndCountsAttempt() {
        var job = ProcessingJob(
            kind: .pendantSync,
            state: .failed,
            progress: 0.6,
            attempts: 2,
            errorMessage: "Disconnected"
        )

        job.retry()

        XCTAssertEqual(job.state, .queued)
        XCTAssertEqual(job.progress, 0)
        XCTAssertEqual(job.attempts, 3)
        XCTAssertNil(job.errorMessage)
    }

    func testOnlyCompleteHashVerificationPermitsCleanup() {
        XCTAssertFalse(SyncVerification.pending.permitsDeviceCleanup)
        XCTAssertFalse(SyncVerification.verified(rawPageHash: "raw", audioHash: "").permitsDeviceCleanup)
        XCTAssertTrue(SyncVerification.verified(rawPageHash: "raw", audioHash: "audio").permitsDeviceCleanup)
    }

    func testAssociatedValueModelsRoundTripThroughCodable() throws {
        let original = Recording(
            title: "Pendant sample",
            source: .pendant(deviceName: "P-1"),
            startedAt: Date(timeIntervalSince1970: 10),
            endedAt: Date(timeIntervalSince1970: 20),
            status: .processing,
            tags: ["sample"]
        )

        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(Recording.self, from: data)

        XCTAssertEqual(decoded, original)
    }

    func testRecordingSummaryParsesCleanJSON() {
        let raw = #"{"title":"Standup","summary":"Team synced on the release.","decisions":["Ship Tuesday"],"actionItems":[{"text":"File the ticket","owner":"Alice"},"Follow up with QA"]}"#
        let summary = RecordingSummary.parse(raw)
        XCTAssertEqual(summary.title, "Standup")
        XCTAssertEqual(summary.summary, "Team synced on the release.")
        XCTAssertEqual(summary.decisions, ["Ship Tuesday"])
        XCTAssertEqual(summary.actionItems, [ParsedActionItem(text: "File the ticket", owner: "Alice"), ParsedActionItem(text: "Follow up with QA")])
    }

    func testRecordingSummaryParsesDecisionsActionItemsAndQuestions() {
        let parsed = RecordingSummary.parse(#"""
        {"summary":"s","decisions":["Ship Friday"],
         "actionItems":[{"text":"Send deck","owner":"Anna"},"Book room"],
         "openQuestions":["Who pays?"]}
        """#)
        XCTAssertEqual(parsed.decisions, ["Ship Friday"])
        XCTAssertEqual(parsed.actionItems.map(\.owner), ["Anna", nil])
        XCTAssertEqual(parsed.openQuestions, ["Who pays?"])
    }

    func testRecordingSummaryParsesJSONWrappedInProseAndFence() {
        let raw = "Sure, here you go:\n```json\n{\"summary\": \"Quick sync.\"}\n```"
        let summary = RecordingSummary.parse(raw)
        XCTAssertEqual(summary.summary, "Quick sync.")
        XCTAssertNil(summary.title)
        XCTAssertTrue(summary.decisions.isEmpty)
        XCTAssertTrue(summary.actionItems.isEmpty)
    }

    func testRecordingSummaryFallsBackToRawProseWhenNotJSON() {
        let raw = "Noted: Alice is targeting a Tuesday ship date. Anything else?"
        let summary = RecordingSummary.parse(raw)
        XCTAssertEqual(summary.summary, raw)
        XCTAssertNil(summary.title)
        XCTAssertTrue(summary.decisions.isEmpty)
        XCTAssertTrue(summary.actionItems.isEmpty)
    }

    func testLibraryRecordingLanguageRoundTripsAndDefaultsToNil() throws {
        let noLanguage = LibraryRecording(title: "Untranscribed", source: .imported)
        XCTAssertNil(noLanguage.language)

        let swedish = LibraryRecording(title: "Möte", source: .imported, language: "sv")
        let data = try JSONEncoder().encode(swedish)
        let decoded = try JSONDecoder().decode(LibraryRecording.self, from: data)
        XCTAssertEqual(decoded.language, "sv")
    }

    func testLibrarySortOrderPlacesNilDurationLastInBothDirections() {
        let base = Date(timeIntervalSince1970: 1_000)
        let short = LibraryRecording(title: "Short", source: .imported, startedAt: base, endedAt: base.addingTimeInterval(5))
        let long = LibraryRecording(title: "Long", source: .imported, startedAt: base, endedAt: base.addingTimeInterval(50))
        let unknown = LibraryRecording(title: "Unknown", source: .imported, startedAt: base, endedAt: nil)
        let recordings = [unknown, short, long]

        XCTAssertEqual(LibrarySortOrder.shortest.sort(recordings).map(\.title), ["Short", "Long", "Unknown"])
        XCTAssertEqual(LibrarySortOrder.longest.sort(recordings).map(\.title), ["Long", "Short", "Unknown"])
    }

    func testLibrarySortOrderTitleUsesLocalizedStandardOrdering() {
        let base = Date(timeIntervalSince1970: 1_000)
        let recordings = ["Item 10", "item 2", "Item 1"].map {
            LibraryRecording(title: $0, source: .imported, startedAt: base)
        }
        XCTAssertEqual(LibrarySortOrder.title.sort(recordings).map(\.title), ["Item 1", "item 2", "Item 10"])
    }

    private func pendantRecording(key: String? = nil, start: TimeInterval, end: TimeInterval?, source: RecordingSource = .pendant(deviceName: "Pendant")) -> LibraryRecording {
        LibraryRecording(
            title: "r", source: source,
            startedAt: Date(timeIntervalSince1970: start),
            endedAt: end.map { Date(timeIntervalSince1970: $0) },
            pendantEncounterKey: key
        )
    }

    func testPendantEncounterMatchesByKeyBeforeAnythingElse() {
        let other = pendantRecording(key: "b", start: 100, end: 200)
        let target = pendantRecording(key: "a", start: 999, end: 1000)
        XCTAssertEqual([other, target].recordingForPendantEncounter(keys: ["a"], startedAt: nil)?.id, target.id)
    }

    func testLegacyRecordingsMatchByStartTimeAndTheLongestWins() {
        let short = pendantRecording(start: 100, end: 340)
        let long = pendantRecording(start: 100, end: 2_000)
        let elsewhere = pendantRecording(start: 5_000, end: 6_000)
        let match = [short, long, elsewhere].recordingForPendantEncounter(keys: ["new"], startedAt: Date(timeIntervalSince1970: 100))
        XCTAssertEqual(match?.id, long.id)
    }

    func testNoMatchWithoutPlausibleStartOrForNonPendantRecordings() {
        let legacy = pendantRecording(start: 100, end: 200)
        let mac = pendantRecording(start: 100, end: 200, source: .systemAudio)
        XCTAssertNil([legacy].recordingForPendantEncounter(keys: ["new"], startedAt: nil))
        XCTAssertNil([mac].recordingForPendantEncounter(keys: ["new"], startedAt: Date(timeIntervalSince1970: 100)))
    }

    func testRecordingsSavedBeforeEncounterKeysStillDecode() throws {
        let original = pendantRecording(key: "a", start: 100, end: 200)
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(original)) as! [String: Any]
        json.removeValue(forKey: "pendantEncounterKey")
        let decoded = try JSONDecoder().decode(LibraryRecording.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(decoded.pendantEncounterKey)
    }

    func testEditsLaidOverANewerRecordingKeepOnlyWhatTheUserChanged() {
        let original = LibraryRecording(title: "Pendant recording", source: .imported, notes: "old notes")
        let baseline = RecordingEdits(original)

        // The user rewrote the notes while a summary generated a new title and transcript.
        var draft = original
        draft.notes = "my notes"
        var updated = original
        updated.title = "Grocery run"
        updated.transcriptSegments = [TranscriptSegment(startTime: 0, endTime: 1, text: "milk")]

        let merged = RecordingEdits(draft).applied(to: updated, since: baseline)
        XCTAssertEqual(merged.notes, "my notes")
        XCTAssertEqual(merged.title, "Grocery run", "an untouched field follows the library")
        XCTAssertEqual(merged.transcriptSegments.map(\.text), ["milk"])
    }

    func testEditsChangeNothingWhenTheUserTouchedNothing() {
        let original = LibraryRecording(title: "A", source: .imported, notes: "n", tags: ["x"])
        var updated = original
        updated.title = "B"
        XCTAssertEqual(RecordingEdits(original).applied(to: updated, since: RecordingEdits(original)), updated)
    }

    func testLibraryFilterMatchesDateSourceAndTag() {
        let day = Date(timeIntervalSince1970: 1_700_000_000)
        let pendant = LibraryRecording(title: "A", source: .pendant(deviceName: "Pendant"), startedAt: day, tags: ["Work"])
        let mac = LibraryRecording(title: "B", source: .macApplication(name: "Zoom"), startedAt: day.addingTimeInterval(86_400))
        XCTAssertTrue(LibraryFilter(from: day, until: day.addingTimeInterval(1), source: .pendant, tag: "work").matches(pendant))
        XCTAssertFalse(LibraryFilter(until: day).matches(pendant), "until is exclusive")
        XCTAssertFalse(LibraryFilter(source: .mac).matches(pendant))
        XCTAssertTrue(LibraryFilter(source: .mac).matches(mac))
        XCTAssertFalse(LibraryFilter(tag: "work").matches(mac))
    }

    func testIDPrefixResolution() throws {
        let a = UUID(uuidString: "AAAA1111-0000-0000-0000-000000000000")!
        let b = UUID(uuidString: "AAAA2222-0000-0000-0000-000000000000")!
        XCTAssertEqual(try [a, b].resolve("aaaa1"), a)
        XCTAssertEqual(try [a, b].resolve(b.uuidString), b)
        XCTAssertThrowsError(try [a, b].resolve("aaaa")) { XCTAssertEqual($0 as? LibraryIDError, .ambiguous("aaaa", [a, b])) }
        XCTAssertThrowsError(try [a, b].resolve("zz")) { XCTAssertEqual($0 as? LibraryIDError, .notFound("zz")) }
        XCTAssertThrowsError(try [a, b].resolve(""))
    }

    func testTranscriptWindowKeepsOverlappingSegments() {
        let recording = LibraryRecording(title: "T", source: .imported, transcriptSegments: [
            TranscriptSegment(startTime: 0, endTime: 10, text: "one"),
            TranscriptSegment(startTime: 10, endTime: 20, text: "two"),
            TranscriptSegment(startTime: 30, endTime: 40, text: "three")
        ])
        XCTAssertEqual(recording.transcript(from: 15, to: 35).map(\.text), ["two", "three"])
        XCTAssertEqual(recording.transcript(to: 5).map(\.text), ["one"])
        XCTAssertEqual(recording.transcript().count, 3)
    }

    func testBurstsAndTheClockToAudioMapping() throws {
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        func anchor(_ offset: Double, _ wall: Double) -> ClockAnchor { ClockAnchor(audioOffset: offset, wallTime: t.addingTimeInterval(wall)) }
        // Burst 1: audio 0-3 at clock 0-3. Then 57 s of silence. Burst 2: audio 3-6 at clock 60-63.
        var recording = LibraryRecording(title: "T", source: .systemAudio, startedAt: t)
        recording.clockAnchors = [anchor(0, 0), anchor(1.5, 1.5), anchor(3, 60), anchor(4.5, 61.5)]
        let bursts = recording.bursts(audioSeconds: 6)
        XCTAssertEqual(bursts.count, 2)
        XCTAssertEqual(bursts[0].audioEnd, 3)
        XCTAssertEqual(bursts[0].wallEnd, t.addingTimeInterval(3))
        XCTAssertEqual(bursts[1].audioStart, 3)
        XCTAssertEqual(bursts[1].wallEnd, t.addingTimeInterval(63))
        XCTAssertEqual(recording.wallSpan(audioSeconds: 6), DateInterval(start: t, end: t.addingTimeInterval(63)))

        // Inside a burst, both edges agree.
        XCTAssertEqual(recording.audioOffset(atWallClock: t.addingTimeInterval(61), edge: .start, audioSeconds: 6), 4)
        XCTAssertEqual(recording.audioOffset(atWallClock: t.addingTimeInterval(61), edge: .end, audioSeconds: 6), 4)
        // In the gap: a start moves forward to the next burst, an end back to the previous one.
        XCTAssertEqual(recording.audioOffset(atWallClock: t.addingTimeInterval(30), edge: .start, audioSeconds: 6), 3)
        XCTAssertEqual(recording.audioOffset(atWallClock: t.addingTimeInterval(30), edge: .end, audioSeconds: 6), 3)
        // Outside the recording.
        XCTAssertEqual(recording.audioOffset(atWallClock: t.addingTimeInterval(-10), edge: .start, audioSeconds: 6), 0)
        XCTAssertNil(recording.audioOffset(atWallClock: t.addingTimeInterval(-10), edge: .end, audioSeconds: 6))
        XCTAssertEqual(recording.audioOffset(atWallClock: t.addingTimeInterval(500), edge: .end, audioSeconds: 6), 6)
        XCTAssertNil(recording.audioOffset(atWallClock: t.addingTimeInterval(500), edge: .start, audioSeconds: 6))

        // No anchors: one burst from the start.
        let plain = LibraryRecording(title: "P", source: .systemAudio, startedAt: t, endedAt: t.addingTimeInterval(100))
        XCTAssertEqual(plain.bursts().count, 1)
        XCTAssertEqual(plain.audioOffset(atWallClock: t.addingTimeInterval(40), edge: .start), 40)

        // Which recordings touch a stretch of time.
        let day = DateInterval(start: t.addingTimeInterval(50), end: t.addingTimeInterval(80))
        XCTAssertEqual([recording, plain].overlapping(day, audioSeconds: { $0.title == "T" ? 6 : nil }).map(\.title), ["T", "P"])
        XCTAssertTrue([recording].overlapping(DateInterval(start: t.addingTimeInterval(70), end: t.addingTimeInterval(80)), audioSeconds: { _ in 6 }).isEmpty)

        // An old file has no skip flag.
        let decoded = try JSONDecoder().decode(LibraryRecording.self, from: JSONEncoder().encode(recording))
        XCTAssertFalse(decoded.skipTranscription)
    }

    func testAudioThatOnlyGrewAtTheEndKeepsItsFirstPages() {
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        let old = [ClockAnchor(audioOffset: 0, wallTime: t), ClockAnchor(audioOffset: 1.5, wallTime: t.addingTimeInterval(1.5))]
        let grown = old + [ClockAnchor(audioOffset: 3, wallTime: t.addingTimeInterval(60))]
        XCTAssertTrue(ClockAnchor.extends(old, by: grown))
        XCTAssertFalse(ClockAnchor.extends(old, by: Array(grown.dropFirst())), "an earlier page is missing")
        XCTAssertFalse(ClockAnchor.extends(old, by: [old[0], ClockAnchor(audioOffset: 1.5, wallTime: t.addingTimeInterval(30))] + [grown[2]]), "a page moved")
        XCTAssertFalse(ClockAnchor.extends([], by: grown), "nothing to continue from")
        XCTAssertFalse(ClockAnchor.extends(grown, by: old), "it got shorter")
    }

    func testNewLinesTakeTheLabelsTheOldLinesAlreadyHave() {
        let old = [
            TranscriptSegment(startTime: 0, endTime: 10, text: "a", speaker: "Speaker 1"),
            TranscriptSegment(startTime: 10, endTime: 20, text: "b", speaker: "Speaker 2")
        ]
        // The diarizer of the whole, longer audio calls the voices x (first 10 s, later too), y (10-20 s) and z (new).
        let spans = [
            SpeakerSpan(id: "y", start: 0, end: 10), SpeakerSpan(id: "x", start: 10, end: 20),
            SpeakerSpan(id: "y", start: 20, end: 25), SpeakerSpan(id: "x", start: 25, end: 30), SpeakerSpan(id: "z", start: 30, end: 40)
        ]
        let new = [
            TranscriptSegment(startTime: 20, endTime: 25, text: "c"),
            TranscriptSegment(startTime: 25, endTime: 30, text: "d"),
            TranscriptSegment(startTime: 30, endTime: 40, text: "e"),
            TranscriptSegment(startTime: 50, endTime: 55, text: "f")
        ]
        let all = new.assigningSpeakers(spans, keeping: old)
        XCTAssertEqual(all.map(\.text), ["a", "b", "c", "d", "e", "f"])
        XCTAssertEqual(all.map(\.speaker), ["Speaker 1", "Speaker 2", "Speaker 1", "Speaker 2", "Speaker 3", nil])
    }

    func testTimeOfDayFollowsThePagesAcrossGapsAndIsAlways24Hour() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Stockholm")!
        let day = calendar.date(from: DateComponents(year: 2026, month: 12, day: 4, hour: 9, minute: 0))!
        var recording = LibraryRecording(title: "Dag", source: .systemAudio, startedAt: day)
        // Without anchors: start plus offset.
        XCTAssertEqual(recording.clockText(atOffset: 90, calendar: calendar), "09:01:30")
        // Two pages: the second starts 600 s into the audio but at 14:00, five hours after the first (the audio has no silence in it).
        let second = calendar.date(from: DateComponents(year: 2026, month: 12, day: 4, hour: 14, minute: 0, second: 0))!
        recording.clockAnchors = [ClockAnchor(audioOffset: 0, wallTime: day), ClockAnchor(audioOffset: 600, wallTime: second)]
        XCTAssertEqual(recording.clockText(atOffset: 599, calendar: calendar), "09:09:59")
        XCTAssertEqual(recording.clockText(atOffset: 600, calendar: calendar), "14:00:00")
        XCTAssertEqual(recording.clockText(atOffset: 3_725, seconds: false, calendar: calendar), "14:52")
        let afternoon = calendar.date(from: DateComponents(year: 2026, month: 12, day: 4, hour: 15, minute: 5, second: 7))!
        recording.clockAnchors = [ClockAnchor(audioOffset: 0, wallTime: afternoon)]
        XCTAssertEqual(recording.clockText(atOffset: 0, calendar: calendar), "15:05:07", "24-hour, not 3:05 PM")
        // An old library file has no anchors at all.
        let old = try JSONDecoder().decode(LibraryRecording.self, from: JSONEncoder().encode(recording))
        XCTAssertEqual(old.clockAnchors, recording.clockAnchors)
    }

    func testMarkdownIncludesSummaryTasksAndTimestamps() {
        let id = UUID()
        let recording = LibraryRecording(
            id: id, title: "Budget", source: .imported, tags: ["work"],
            transcriptSegments: [TranscriptSegment(startTime: 65, endTime: 70, text: "Send it.")],
            generatedArtifacts: [LibraryGeneratedArtifact(kind: "summary · ok", text: "Launch moved.")],
            actionItems: [ActionItem(text: "Send budget", owner: "Marta", recordingID: id), ActionItem(text: "Done thing", state: .completed, recordingID: id)]
        )
        let text = recording.markdown()
        XCTAssertTrue(text.hasPrefix("# Budget"))
        XCTAssertTrue(text.contains("## Summary\n\nLaunch moved."))
        XCTAssertTrue(text.contains("- [ ] Send budget (Marta)"))
        XCTAssertTrue(text.contains("- [x] Done thing"))
        XCTAssertTrue(text.contains("**\(recording.clockText(atOffset: 65))** Send it."), "the time of day, not the offset")
        XCTAssertFalse(text.contains("## Notes"))
    }

    func testDayGroupsSplitConsecutiveDays() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let now = Date(timeIntervalSince1970: 1_765_000_000) // 2025-12-06 06:26 UTC
        func rec(_ offset: TimeInterval) -> LibraryRecording {
            LibraryRecording(title: "r", source: .imported, startedAt: now.addingTimeInterval(offset))
        }
        let groups = LibraryDayGroup.groups([rec(-60), rec(-3_600), rec(-86_400), rec(-40 * 86_400)], now: now, calendar: calendar)
        XCTAssertEqual(groups.map(\.title).prefix(2), ["Today", "Yesterday"])
        XCTAssertEqual(groups.map { $0.recordings.count }, [2, 1, 1])
        XCTAssertEqual(groups.count, 4 - 1)
    }

    func testTranscriptCutSplitsByStartTimeAndRebasesLaterPieces() {
        let segments = [
            TranscriptSegment(startTime: 0, endTime: 10, text: "a"),
            TranscriptSegment(startTime: 20, endTime: 30, text: "b"),
            TranscriptSegment(startTime: 61, endTime: 70, text: "c"),
            TranscriptSegment(startTime: 90, endTime: 95, text: "d")
        ]
        // Cut at 60 s on a page boundary of 59.2 s, and at 20 s exactly on a line, given out of order.
        let pieces = segments.cut(at: [TranscriptCut(time: 60, audioOffset: 59.2), TranscriptCut(time: 20, audioOffset: 19.5)])
        XCTAssertEqual(pieces.map { $0.map(\.text) }, [["a"], ["b"], ["c", "d"]])
        XCTAssertEqual(pieces[1][0].startTime, 0.5, accuracy: 0.001)
        XCTAssertEqual(pieces[2][0].startTime, 1.8, accuracy: 0.001)
        XCTAssertEqual(pieces[2][1].endTime, 95 - 59.2, accuracy: 0.001)
        XCTAssertEqual([TranscriptSegment]().cut(at: [TranscriptCut(time: 5, audioOffset: 5)]).map(\.count), [0, 0])
    }

    func testPendantEncounterMatchPrefersTheEarliestRecording() {
        let early = LibraryRecording(title: "early", source: .pendant(deviceName: "P"), startedAt: Date(timeIntervalSince1970: 100), pendantEncounterKey: "k1")
        let late = LibraryRecording(title: "late", source: .pendant(deviceName: "P"), startedAt: Date(timeIntervalSince1970: 200), pendantEncounterKey: "k2")
        XCTAssertEqual([late, early].recordingForPendantEncounter(keys: ["k1", "k2"], startedAt: nil)?.title, "early")
    }

    func testEnglishTranscriptRoundTripsAndOlderLibrariesStillDecode() throws {
        let english = [TranscriptSegment(startTime: 0, endTime: 2, text: "Hello")]
        let recording = LibraryRecording(title: "T", source: .imported, transcriptSegments: [TranscriptSegment(startTime: 0, endTime: 2, text: "Hej")], englishSegments: english, language: "sv")
        let data = try JSONEncoder().encode(recording)
        XCTAssertEqual(try JSONDecoder().decode(LibraryRecording.self, from: data).englishSegments, english)

        // A library written before translations existed has no englishSegments key at all.
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        json.removeValue(forKey: "englishSegments")
        let legacy = try JSONDecoder().decode(LibraryRecording.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertTrue(legacy.englishSegments.isEmpty)
        XCTAssertEqual(legacy.transcriptSegments.map(\.text), ["Hej"])
    }
}

final class ActionItemTests: XCTestCase {
    func testOldJSONDecodesWithoutSourceOrEditFields() throws {
        let json = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","text":"Ship","state":"open"}"#
        let item = try JSONDecoder().decode(ActionItem.self, from: Data(json.utf8))
        XCTAssertNil(item.sourceSegmentID)
        XCTAssertNil(item.editedFrom)
    }

    func testResummarizingKeepsEditsAndCompletion() {
        var edited = ActionItem(text: "Send report")
        edited.edit(text: "Send the report to Kim")
        edited.edit(text: "Send the Q3 report to Kim")
        let done = ActionItem(text: "Book room", state: .completed)
        let dropped = ActionItem(text: "No longer found")

        let result = [edited, done, dropped].resummarized(with: [ActionItem(text: "send report"), ActionItem(text: "Book room")])

        XCTAssertEqual(result.map(\.text), ["Send the Q3 report to Kim", "Book room"])
        XCTAssertEqual(result.last?.state, .completed)
    }

    func testExportingOnePartLeavesTheRestOut() {
        let recording = LibraryRecording(title: "Budget", source: .systemAudio, notes: "private",
                                         transcriptSegments: [TranscriptSegment(startTime: 0, endTime: 1, text: "hello")],
                                         actionItems: [ActionItem(text: "Send budget")])

        let tasks = recording.export(.actionItems, plain: true)

        XCTAssertTrue(tasks.hasPrefix("Budget\n"))
        XCTAssertTrue(tasks.contains("Action items\n\n- [ ] Send budget"))
        XCTAssertFalse(tasks.contains("private"))
        XCTAssertFalse(tasks.contains("hello"))
        XCTAssertFalse(recording.export(plain: true).contains("**"))
        XCTAssertFalse(recording.has(.summary))
    }

    func testSummaryWaitsForEveryUnnamedSpeaker() {
        func line(_ speaker: String?) -> TranscriptSegment { TranscriptSegment(startTime: 0, endTime: 1, text: "x", speaker: speaker) }
        var recording = LibraryRecording(title: "t", source: .systemAudio, transcriptSegments: [line("Speaker 1"), line("Speaker 2")])
        XCTAssertTrue(recording.hasUnnamedSpeakers)
        recording.speakerNames = ["Speaker 1": "Anna"]
        XCTAssertTrue(recording.hasUnnamedSpeakers)
        recording.speakerNames["Speaker 2"] = "Bo"
        XCTAssertFalse(recording.hasUnnamedSpeakers)
        XCTAssertTrue(LibraryRecording(title: "t", source: .systemAudio, transcriptSegments: [line("Speaker 1"), line("Speaker 1")]).hasUnnamedSpeakers)
        XCTAssertFalse(LibraryRecording(title: "t", source: .systemAudio, transcriptSegments: [line(nil)]).hasUnnamedSpeakers)
    }

    func testTaskSentToRemindersSurvivesResummarizing() {
        var sent = ActionItem(text: "Call Kim")
        sent.markSentToReminders()

        let result = [sent].resummarized(with: [ActionItem(text: "Call Kim")])

        XCTAssertEqual(result, [sent])
    }

    func testActionItemTimeStampFindsItsLine() {
        let first = TranscriptSegment(startTime: 0, endTime: 5, text: "hello")
        let later = TranscriptSegment(startTime: 90, endTime: 95, text: "I will send it")
        let recording = LibraryRecording(title: "t", source: .systemAudio, startedAt: Date(timeIntervalSince1970: 0), transcriptSegments: [first, later])
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!

        let parsed = RecordingSummary.parse(#"{"summary":"s","actionItems":[{"text":"send","at":"[00:01]"}]}"#)

        XCTAssertEqual(recording.segmentID(atClock: parsed.actionItems[0].at, calendar: calendar), later.id)
        XCTAssertNil(recording.segmentID(atClock: "23:59", calendar: calendar))
    }
}
