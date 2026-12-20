@testable import Domain
import XCTest

final class StretchPlanTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func time(_ seconds: Double) -> Date { start.addingTimeInterval(seconds) }
    private func stretch(_ from: Double, _ to: Double) -> DateInterval { DateInterval(start: time(from), end: time(to)) }

    private func capture(_ seconds: Double = 60, source: RecordingSource = .systemAudio, at: Double = 0) -> LibraryRecording {
        LibraryRecording(title: "C", source: source, mediaRelativePath: "x.m4a", startedAt: time(at), endedAt: time(at + seconds))
    }

    /// A Pendant recording of pages of 1.5 s, in parts that each start at a time on the clock.
    private func pendant(_ parts: [(pages: Int, wall: Double)]) -> (recording: LibraryRecording, audio: StretchAudio) {
        var recording = LibraryRecording(title: "P", source: .pendant(deviceName: "P"), mediaRelativePath: "x.wav", startedAt: time(parts[0].wall))
        var starts: [Double] = []
        for part in parts {
            for page in 0..<part.pages {
                let audio = Double(starts.count) * 1.5
                recording.clockAnchors.append(ClockAnchor(audioOffset: audio, wallTime: time(part.wall + Double(page) * 1.5)))
                starts.append(audio)
            }
        }
        return (recording, StretchAudio(seconds: Double(starts.count) * 1.5, pageStarts: starts))
    }

    private func plan(_ outcome: StretchOutcome, line: UInt = #line) throws -> StretchPlan {
        guard case .plan(let plan) = outcome else { XCTFail("\(outcome)", line: line); throw CancellationError() }
        return plan
    }

    private func check(_ outcome: StretchOutcome, _ cutStart: Double?, _ cutEnd: Double?, outside: Double = 0, keptAtStart: Double = 0, keptAtEnd: Double = 0, line: UInt = #line) throws {
        let plan = try plan(outcome, line: line)
        XCTAssertEqual(plan.cutStart ?? -1, cutStart ?? -1, accuracy: 0.0001, "start", line: line)
        XCTAssertEqual(plan.cutEnd ?? -1, cutEnd ?? -1, accuracy: 0.0001, "end", line: line)
        XCTAssertEqual(plan.outside, outside, accuracy: 0.0001, "outside", line: line)
        XCTAssertEqual(plan.keptAtStart, keptAtStart, accuracy: 0.0001, "kept at the start", line: line)
        XCTAssertEqual(plan.keptAtEnd, keptAtEnd, accuracy: 0.0001, "kept at the end", line: line)
    }

    // MARK: - One limit

    func testExactlyOneSecondIsAPieceOfItsOwn() throws {
        let audio = StretchAudio(seconds: 60)
        for from in stride(from: 1.0, to: 58, by: 0.1) {
            let plan = try plan(capture().plan(for: stretch(from, from + 1), audio: audio))
            let left = 60 - plan.to
            XCTAssertEqual(captureCuts(at: plan.cutTimes, seconds: 60).count, left < 0.999 ? 1 : 2, "\(from)")
        }
        XCTAssertEqual(captureCuts(at: [10, 11], seconds: 60), [0, 1])
        XCTAssertEqual(captureCuts(at: [11, 10], seconds: 60), [1, 0])
        XCTAssertEqual(captureCuts(at: [0.5, 10, 10.5, 59.5], seconds: 60), [1], "no piece shorter than a second")
        XCTAssertEqual(captureCuts(at: [1, 59], seconds: 60), [0, 1])
    }

    // MARK: - The snap

    func testOnlyLessThanASecondIsTakenAlongAtTheStartAndTheEnd() throws {
        let audio = StretchAudio(seconds: 60)
        try check(capture().plan(for: stretch(1.9, 10), audio: audio), 1.9, 10)
        try check(capture().plan(for: stretch(1, 10), audio: audio), 1, 10)
        try check(capture().plan(for: stretch(0.9, 10), audio: audio), nil, 10, outside: 0.9)
        try check(capture().plan(for: stretch(30, 58.1), audio: audio), 30, 58.1)
        try check(capture().plan(for: stretch(30, 59.2), audio: audio), 30, nil, outside: 0.8)
        XCTAssertTrue(try plan(capture().plan(for: stretch(0.5, 59.5), audio: audio)).isWhole)
        XCTAssertFalse(try plan(capture().plan(for: stretch(1.9, 58.1), audio: audio)).isWhole)
    }

    func testTheSnapNeverCrossesAGap() throws {
        var first = capture(21.9)
        first.clockAnchors = [ClockAnchor(audioOffset: 0, wallTime: start), ClockAnchor(audioOffset: 1.9, wallTime: time(3_600))]
        try check(first.plan(for: stretch(3_000, 4_000), audio: StretchAudio(seconds: 21.9)), 1.9, nil)
        // Less than a second of sound, but on the other side of the gap.
        first.clockAnchors[1] = ClockAnchor(audioOffset: 0.6, wallTime: time(3_600))
        try check(first.plan(for: stretch(3_000, 4_000), audio: StretchAudio(seconds: 21.9)), 0.6, nil)
        try check(first.plan(for: stretch(3_600.5, 4_000), audio: StretchAudio(seconds: 21.9)), 1.1, nil)
        var last = capture(20.6)
        last.clockAnchors = [ClockAnchor(audioOffset: 0, wallTime: start), ClockAnchor(audioOffset: 20, wallTime: time(3_600))]
        try check(last.plan(for: stretch(-10, 100), audio: StretchAudio(seconds: 20.6)), nil, 20)
        let (recording, audio) = pendant([(1, 0), (10, 3_600)])
        try check(recording.plan(for: stretch(3_000, 4_000), audio: audio), 1.5, nil)
    }

    func testWholeRecordingsAreCoveredOnlyWithoutAGap() {
        XCTAssertTrue(capture().isCovered(by: stretch(0, 60), audioSeconds: 60))
        XCTAssertTrue(capture().isCovered(by: stretch(0.9, 59.1), audioSeconds: 60))
        XCTAssertFalse(capture().isCovered(by: stretch(1.1, 60), audioSeconds: 60))
        XCTAssertTrue(capture(0.5).isCovered(by: stretch(-1, 1), audioSeconds: 0.5), "a very short recording")
        var gap = capture(20.2)
        gap.clockAnchors = [ClockAnchor(audioOffset: 0, wallTime: start), ClockAnchor(audioOffset: 0.2, wallTime: time(1.5))]
        XCTAssertFalse(gap.isCovered(by: stretch(0.9, 100), audioSeconds: 20.2), "the sound before the gap is not selected")
        XCTAssertTrue(gap.isCovered(by: stretch(0, 100), audioSeconds: 20.2))
    }

    // MARK: - Pages

    func testEachEdgeGoesToTheNearestPage() throws {
        let (recording, audio) = pendant([(40, 0)])
        func at(_ from: Double, _ to: Double) -> StretchOutcome { recording.plan(for: stretch(from, to), audio: audio) }
        try check(at(10.4, 11.4), 10.5, 12, outside: 0.6, keptAtStart: 0.1)
        try check(at(10.6, 11.8), 10.5, 12, outside: 0.3)
        try check(at(9.75, 14.25), 10.5, 13.5, keptAtStart: 0.75, keptAtEnd: 0.75) // a half takes less
        try check(at(0.5, 10.5), nil, 10.5, outside: 0.5)
        try check(at(0.9, 10.5), 1.5, 10.5, keptAtStart: 0.6)
        try check(at(30, 59.5), 30, nil, outside: 0.5)
        try check(at(30, 58.9), 30, 58.5, keptAtEnd: 0.4)
    }

    func testRoundingTakesNoSoundFromTheOtherSideOfAGap() throws {
        let (recording, audio) = pendant([(10, 0), (10, 3_600)]) // 0-15 s and 15-30 s of the audio
        func at(_ from: Double, _ to: Double) -> StretchOutcome { recording.plan(for: stretch(from, to), audio: audio) }
        try check(at(3, 14.9), 3, 15, outside: 0.1)
        try check(at(3_600.1, 3_609), 15, 24, outside: 0.1)
        try check(at(14.5, 3_609), 15, 24, keptAtStart: 0.5)
        try check(at(3, 3_600.5), 3, 15, keptAtEnd: 0.5)
        let before = try plan(at(3, 3_600.5))
        XCTAssertEqual(before.end.timeIntervalSince(start), 15, accuracy: 0.001)
        let after = try plan(at(14.5, 3_609))
        XCTAssertEqual(after.start.timeIntervalSince(start), 3_600, accuracy: 0.001)
        XCTAssertEqual(at(14.4, 3_600.6), .refused(.lessThanOnePage))
    }

    /// An edge moves by at most half of its page, but for the snap, and at least half of what goes was selected.
    func testNoEdgeMovesFarForAnyPageLength() {
        let lengths: [[Double]] = [[0.5], [0.8], [1.5], [2], [3], [5], [1.5, 0.3], [1.5, 1.5, 0.7, 1.2], [0.04]]
        for cycle in lengths {
            for gapAfter in [nil, 3, 8] as [Int?] {
                var recording = LibraryRecording(title: "P", source: .pendant(deviceName: "P"), mediaRelativePath: "x.wav", startedAt: start)
                var edges = [0.0], wall = 0.0
                for page in 0..<(cycle == [0.04] ? 200 : 17) {
                    if page == gapAfter { wall += 500 }
                    recording.clockAnchors.append(ClockAnchor(audioOffset: edges.last!, wallTime: time(wall)))
                    wall += cycle[page % cycle.count]
                    edges.append(edges.last! + cycle[page % cycle.count])
                }
                let seconds = edges.last!, gap = gapAfter.map { edges[$0] }
                let audio = StretchAudio(seconds: seconds, pageStarts: Array(edges.dropLast()))
                var accepted = 0
                for from in stride(from: 0.0, to: seconds, by: 0.13) {
                    for length in [1, 1.1, 1.6, 2.4, 4.7, 11, 30] where from + length <= seconds {
                        let to = from + length
                        // From the sound at `from` to the sound just before `to`, on the clock.
                        let interval = DateInterval(start: recording.wallClock(atOffset: from + 0.00001), end: recording.wallClock(atOffset: to - 0.00001))
                        guard case .plan(let plan) = recording.plan(for: interval, audio: audio) else { continue }
                        accepted += 1
                        let name = "\(cycle) gap \(gapAfter ?? -1): \(from)-\(to) gives \(plan.from)-\(plan.to)"
                        func check(_ edge: Double, _ moved: Double, atTheEdge: Bool, leftOver: (Double) -> Double) {
                            let page = edges.lastIndex { $0 <= edge + 0.0001 }.map { min($0, edges.count - 2) } ?? 0
                            let half = (edges[page + 1] - edges[page]) / 2
                            if abs(moved - edge) <= half + 0.01 { return }
                            let near = edges.min { abs($0 - edge) < abs($1 - edge) }!
                            let sameBurst = gap.map { (near < $0) == (moved < $0) } ?? true
                            XCTAssertTrue(atTheEdge && leftOver(near) < 1 && sameBurst, name)
                        }
                        check(from, plan.from, atTheEdge: plan.from == 0) { $0 }
                        check(to, plan.to, atTheEdge: plan.to == seconds) { seconds - $0 }
                        let selected = min(to, plan.to) - max(from, plan.from)
                        XCTAssertGreaterThanOrEqual(selected, plan.seconds / 2 - 0.01, name)
                        for cut in plan.cutTimes { XCTAssertTrue(edges.contains { abs($0 - cut) < 0.000001 }, name) }
                    }
                }
                XCTAssertGreaterThan(accepted, 20, "\(cycle)")
            }
        }
    }

    func testAStretchThatIsMostlyOutsideIsRefused() {
        let (recording, _) = pendant([(4, 0)])
        var long = recording
        long.clockAnchors = [ClockAnchor(audioOffset: 0, wallTime: start)]
        XCTAssertEqual(long.plan(for: stretch(6, 7), audio: StretchAudio(seconds: 15, pageStarts: [0, 5, 8, 11])), .refused(.mostlyOutside))
        XCTAssertEqual(capture(2.9).plan(for: stretch(0.95, 1.95), audio: StretchAudio(seconds: 2.9)), .refused(.mostlyOutside))
    }

    func testAStretchInsideOnePageIsRefusedBeforeTheDialog() {
        let (recording, audio) = pendant([(40, 0)])
        for action in [StretchSound.Action.cut, .delete] {
            XCTAssertEqual(recording.plan(for: stretch(11.3, 12.4), audio: audio).problem(for: action), StretchOutcome.lessThanOnePageProblem)
            XCTAssertEqual(recording.plan(for: stretch(1, 2.1), audio: audio).problem(for: action), StretchOutcome.lessThanOnePageProblem)
        }
        let (one, page) = pendant([(1, 0)])
        XCTAssertEqual(one.plan(for: stretch(0, 1), audio: StretchAudio(seconds: 3, pageStarts: page.pageStarts)).problem(for: .delete), StretchOutcome.onePageProblem)
        XCTAssertEqual(one.plan(for: stretch(2.5, 9), audio: StretchAudio(seconds: 10, pageStarts: [0, 8])).problem(for: .delete), StretchOutcome.firstPageProblem)
    }

    func testThePlanHasTheRealEdges() throws {
        let (recording, audio) = pendant([(40, 0)])
        let plan = try plan(recording.plan(for: stretch(10.6, 20), audio: audio))
        try check(.plan(plan), 10.5, 19.5, outside: 0.1, keptAtEnd: 0.5)
        XCTAssertEqual(plan.seconds, 9, accuracy: 0.0001)
        XCTAssertEqual(plan.start.timeIntervalSince(start), 10.5, accuracy: 0.001)
        XCTAssertEqual(plan.end.timeIntervalSince(start), 19.5, accuracy: 0.001)
        // An edge exactly on a page is on that page, whatever the rounding of the date.
        for page in 1..<30 {
            try check(recording.plan(for: stretch(Double(page) * 1.5, Double(page + 3) * 1.5), audio: audio), Double(page) * 1.5, Double(page + 3) * 1.5)
        }
        // The last sound that goes is before the gap, and not where the clock goes on after it.
        let (two, pages) = pendant([(10, 0), (10, 3_600)])
        let first = try self.plan(two.plan(for: stretch(3, 1_000), audio: pages))
        XCTAssertEqual(first.cutEnd, 15)
        XCTAssertEqual(first.end.timeIntervalSince(start), 15, accuracy: 0.001)
    }

    // MARK: - What the user is told

    func testTheDialogSaysWhatGoes() throws {
        let (recording, audio) = pendant([(40, 0)])
        XCTAssertEqual(try plan(recording.plan(for: stretch(10.6, 20), audio: audio)).deleteMessage(for: recording),
                       "9.0 s of sound is removed permanently. This takes 0.1 s of sound outside your selection. The last 0.5 s of your selection stay. This can't be undone. What is left stays in the library.")
        let whole = recording.plan(for: stretch(0.7, 59.8), audio: audio)
        XCTAssertEqual(try plan(whole).deleteMessage(for: recording),
                       "This is the whole recording. Its audio, transcript, summary, notes and tasks are removed permanently. This takes 0.9 s of sound outside your selection. This can't be undone.")
        XCTAssertEqual(whole.problem(for: .cut), "That is the whole recording")
        XCTAssertNil(whole.problem(for: .delete))
        XCTAssertNil(try plan(recording.plan(for: stretch(15, 30), audio: audio)).difference)
    }

    func testTheDialogCountsTheLinesAndNamesTheSummary() throws {
        var (recording, audio) = pendant([(40, 0)])
        func lines(_ times: (Double, Double)...) { recording.transcriptSegments = times.map { TranscriptSegment(startTime: $0.0, endTime: $0.1, text: "x") } }
        func message(_ from: Double, _ to: Double) throws -> String { try plan(recording.plan(for: stretch(from, to), audio: audio)).deleteMessage(for: recording) }
        let end = " This can't be undone. What is left stays in the library."

        lines((0, 5), (10.5, 12), (12, 13.5), (20, 25))
        XCTAssertEqual(try message(10.5, 13.5), "3.0 s of sound and 2 transcript lines are removed permanently." + end)
        XCTAssertEqual(try message(6, 9), "3.0 s of sound is removed permanently. No transcript line goes." + end)
        lines((10.4, 14), (20, 25))
        XCTAssertEqual(try message(10.5, 13.5), "3.0 s of sound and 1 transcript line are removed permanently. 1 line that goes leaves part of its sound." + end)
        lines((20.3, 25), (0, 3))
        XCTAssertEqual(try message(0, 21), "21.0 s of sound and 1 transcript line are removed permanently. 1 line that stays loses part of its sound." + end)
        lines((8, 11), (10.4, 13.5), (13, 18))
        XCTAssertEqual(try message(10.5, 13.5), "3.0 s of sound and 1 transcript line are removed permanently. 2 lines that stay lose part of their sound, and 1 line that goes leaves part of its sound." + end)

        lines((9, 21))
        XCTAssertEqual(try message(12, 18), "6.0 s of sound is removed permanently. No transcript line goes. 1 line that stays loses part of its sound." + end)
        XCTAssertEqual(try message(12, 19.5), "7.5 s of sound and 1 transcript line are removed permanently. 1 line that goes leaves part of its sound." + end)

        lines((0, 5))
        recording.generatedArtifacts = [LibraryGeneratedArtifact(kind: "clean text", text: "t"), LibraryGeneratedArtifact(kind: "summary", text: "s")]
        XCTAssertEqual(try message(15, 18), "3.0 s of sound is removed permanently. No transcript line goes. The summary and the clean text are also removed, because they are about the whole recording." + end)
        recording.generatedArtifacts.removeFirst()
        XCTAssertEqual(try message(15, 18), "3.0 s of sound is removed permanently. No transcript line goes. The summary is also removed, because it is about the whole recording." + end)
        XCTAssertEqual(try message(0, 60), "This is the whole recording. Its audio, transcript (1 line), summary, notes and tasks are removed permanently. This can't be undone.")
    }

    func testTheNotesMoveOnlyWhenTheFirstPieceGoes() throws {
        let (recording, audio) = pendant([(40, 0)])
        func moves(_ from: Double, _ to: Double) throws -> Bool { try plan(recording.plan(for: stretch(from, to), audio: audio)).leavesNotesBehind }
        XCTAssertTrue(try moves(0, 15))
        XCTAssertFalse(try moves(15, 30), "the first piece that is left has them already")
        XCTAssertFalse(try moves(30, 60))
        XCTAssertFalse(try moves(0, 60), "the user confirmed that the notes and tasks go")
    }

    // MARK: - A recording that grows while it is shown

    func testOldPageStartsStayInUseWhileTheyFit() throws {
        let (old, oldAudio) = pendant([(10, 0), (10, 3_600)])
        var (new, newAudio) = pendant([(10, 0), (24, 3_600), (6, 9_000)])
        new.mediaRelativePath = "y.wav"
        let known = KnownStretchAudio(oldAudio, of: old)
        XCTAssertEqual(known.audio(for: old), oldAudio)
        let used = try XCTUnwrap(known.audio(for: new))
        let blocks = DayBlock.blocks(of: [new], in: stretch(-1_000, 80_000)) { _ in newAudio.seconds }
        func select(_ interval: DateInterval, _ audio: StretchAudio) -> StretchOutcome? { DaySelection(interval, blocks: blocks, audio: [new.id: audio]) { _ in newAudio.seconds }.outcome }
        var same = 0
        for from in stride(from: -0.7, to: 9_020, by: 0.7) where from < 20 || (3_590...3_650).contains(from) || from > 8_990 {
            for length in [1.2, 3, 8, 20, 3_600] {
                let wanted = select(stretch(from, from + length), newAudio), found = select(stretch(from, from + length), used)
                if found == .refused(.notRead) || found == nil { continue }
                XCTAssertEqual(found, wanted, "\(from) \(length)")
                same += 1
            }
        }
        XCTAssertGreaterThan(same, 60)
        XCTAssertEqual(select(stretch(3_606, 3_700), used), .refused(.notRead), "it reaches the end that was read")
        XCTAssertEqual(select(stretch(3_630, 3_634), used), .refused(.notRead), "it is all in the new part")

        var moved = new
        moved.clockAnchors = moved.clockAnchors.map { ClockAnchor(audioOffset: $0.audioOffset + 1.5, wallTime: $0.wallTime) }
        XCTAssertNil(known.audio(for: moved), "a page came before the others")
        XCTAssertNil(KnownStretchAudio(newAudio, of: new).audio(for: old), "it is shorter now")
        var mac = capture()
        let file = KnownStretchAudio(StretchAudio(seconds: 60), of: mac)
        mac.mediaRelativePath = "other.m4a"
        XCTAssertNil(file.audio(for: mac))
        XCTAssertNil(KnownStretchAudio(StretchAudio(seconds: 0, problem: "no"), of: old).audio(for: new))
    }

    func testARunningTranscriptionIsAReasonBeforeTheDialog() {
        let mac = capture(), other = capture(at: 100)
        func select(_ interval: DateInterval, _ id: UUID?) -> DaySelection {
            let blocks = DayBlock.blocks(of: [mac, other], in: stretch(-1_000, 80_000)) { _ in 60 }
            return DaySelection(interval, blocks: blocks, audio: [mac.id: StretchAudio(seconds: 60), other.id: StretchAudio(seconds: 60)], transcribing: id) { _ in 60 }
        }
        for action in [StretchSound.Action.cut, .delete] {
            XCTAssertEqual(select(stretch(10, 20), mac.id).problem(for: action), "Wait for the transcription to finish first")
            XCTAssertNil(select(stretch(10, 20), other.id).problem(for: action))
        }
        XCTAssertNil(select(stretch(10, 20), mac.id).delete(whileCutting: false))
        XCTAssertNotNil(select(stretch(10, 20), nil).delete(whileCutting: false))
        XCTAssertEqual(select(stretch(-1, 61), mac.id).delete(whileCutting: false), .recordings([mac]), "a whole one can go, as before")
    }

    func testAPlanIsNotTrueOfOtherAudio() throws {
        let (recording, audio) = pendant([(40, 0)])
        let chosen = try plan(recording.plan(for: stretch(10.6, 20), audio: audio))
        XCTAssertTrue(chosen.isTrue(of: recording, audio: audio))
        XCTAssertFalse(chosen.isTrue(of: recording, audio: StretchAudio(seconds: 60, pageStarts: audio.pageStarts!.filter { $0 != 10.5 })))
        XCTAssertFalse(chosen.isTrue(of: recording, audio: StretchAudio(seconds: 60, pageStarts: audio.pageStarts, problem: "no")))
        let toTheEnd = try plan(recording.plan(for: stretch(30, 60), audio: audio))
        XCTAssertFalse(toTheEnd.isTrue(of: recording, audio: StretchAudio(seconds: 75, pageStarts: audio.pageStarts)))
        var moved = recording
        moved.clockAnchors = moved.clockAnchors.map { ClockAnchor(audioOffset: $0.audioOffset, wallTime: $0.wallTime.addingTimeInterval(5)) }
        XCTAssertFalse(chosen.isTrue(of: moved, audio: audio))
    }

    // MARK: - The selection in the Day view

    private func select(_ interval: DateInterval, _ recordings: [LibraryRecording], audio: [UUID: StretchAudio]? = nil) -> DaySelection {
        let blocks = DayBlock.blocks(of: recordings, in: stretch(-1_000, 80_000)) { _ in 60 }
        let all = audio ?? Dictionary(uniqueKeysWithValues: recordings.map { ($0.id, StretchAudio(seconds: 60)) })
        return DaySelection(interval, blocks: blocks, audio: all) { _ in 60 }
    }

    func testTheDeleteKeyHasTheBlockersOfTheButton() throws {
        let mac = capture()
        guard case .stretch(let found, let plan)? = select(stretch(10, 20), [mac]).delete(whileCutting: false) else { return XCTFail() }
        XCTAssertEqual(found.id, mac.id)
        XCTAssertEqual(plan.cutTimes, [10, 20])
        XCTAssertNil(select(stretch(10, 20), [mac]).delete(whileCutting: true), "another cut is running")
        XCTAssertNil(select(stretch(10, 10.5), [mac]).delete(whileCutting: false))

        let imported = capture(source: .imported)
        XCTAssertNil(select(stretch(10, 20), [imported]).delete(whileCutting: false))
        XCTAssertEqual(select(stretch(10, 20), [imported]).problem(for: .delete), "Imported recordings can't be cut.")
        XCTAssertEqual(select(stretch(-1, 61), [imported]).delete(whileCutting: true), .recordings([imported]), "a whole one can be deleted")

        let unread = select(stretch(10, 20), [mac], audio: [:])
        XCTAssertNil(unread.delete(whileCutting: false))
        XCTAssertEqual(unread.problem(for: .delete), "The audio of this recording is still being read.")
    }

    func testTheSelectionIsInOneRecording() {
        let two = [capture(), capture(at: 100)]
        XCTAssertEqual(select(stretch(-50, 20), two).block?.id, two[0].id)
        XCTAssertNil(select(stretch(30, 130), two).block)
        XCTAssertNil(select(stretch(30, 130), two).problem(for: .delete))
        XCTAssertNil(select(stretch(30, 130), two).delete(whileCutting: false))
        XCTAssertEqual(select(stretch(10, 10.5), two).problem(for: .delete), "Select at least one second of sound.")
        XCTAssertEqual(select(stretch(0, 160), two).delete(whileCutting: false), .recordings(two))
        XCTAssertEqual(select(stretch(0, 130), two).delete(whileCutting: false), .recordings([two[0]]))
    }

    func testTheBlocksAskOnceForEachLength() {
        var asked = 0
        let recordings = [capture(at: 100), capture(), capture(at: 90_000)]
        let blocks = DayBlock.blocks(of: recordings, in: stretch(0, 80_000)) { _ in asked += 1; return 60 }
        XCTAssertEqual(blocks.map(\.id), [recordings[1].id, recordings[0].id])
        XCTAssertEqual(asked, 3)
        XCTAssertEqual(blocks[0].span, stretch(0, 60))
    }
}
