import Foundation
import XCTest
@testable import PendantKit
import Domain

final class MeetingSummarizerTests: XCTestCase {
    private func segment(_ text: String) -> TranscriptSegment { TranscriptSegment(startTime: 0, endTime: 1, text: text) }
    private func words(_ count: Int) -> String { (1...max(count, 1)).map { "word\($0)" }.prefix(count).joined(separator: " ") }

    func testAClipIsWorthSummarizingFromTwentyWords() {
        XCTAssertEqual(MeetingSummarizer.minimumWords, 20)
        XCTAssertFalse(MeetingSummarizer.isWorthSummarizing([]))
        XCTAssertFalse(MeetingSummarizer.isWorthSummarizing([segment("Hello there")]))
        XCTAssertFalse(MeetingSummarizer.isWorthSummarizing([segment(words(19))]))
        XCTAssertTrue(MeetingSummarizer.isWorthSummarizing([segment(words(20))]))
    }

    func testWordsAreCountedOverAllSegmentsTogether() {
        XCTAssertTrue(MeetingSummarizer.isWorthSummarizing([segment(words(10)), segment("  " + words(10) + "\n")]))
        XCTAssertFalse(MeetingSummarizer.isWorthSummarizing([segment(words(10)), segment(words(9))]))
    }

    func testWordsInAScriptWithoutSpacesAreStillCounted() {
        let short = "こんにちは、元気ですか。"
        let long = "今日は会議で来週の予定について話し合い、新しい計画を決めて、それぞれの担当者が必要な資料を準備することになりました。"
        XCTAssertFalse(MeetingSummarizer.isWorthSummarizing([segment(short)]))
        XCTAssertTrue(MeetingSummarizer.isWorthSummarizing([segment(long)]), "one sentence with no spaces is not one word")
        XCTAssertFalse(MeetingSummarizer.isWorthSummarizing([segment("今日は会議です")]))
    }

    func testSystemPromptNamesTheSpokenLanguage() async throws {
        let backend = CapturingSummaryBackend()
        _ = try await MeetingSummarizer(backend: backend).summarize(transcript: "hej", languages: ["sv"])
        XCTAssertTrue(backend.capturedSystem?.contains("Swedish") ?? false)
    }

    func testAMixedTranscriptIsSummarizedInItsMainLanguage() {
        let prompt = MeetingSummarizer.systemPrompt(languages: ["hi", "en"])
        XCTAssertTrue(prompt.contains("several languages: Hindi and English"))
        XCTAssertTrue(prompt.contains(" in Hindi."))
        XCTAssertFalse(prompt.contains(" in English."))
    }

    func testSystemPromptTellsModelToSayWhenTranscriptIsNotRealSpeech() {
        let prompt = MeetingSummarizer.systemPrompt(languages: [])
        XCTAssertTrue(prompt.contains("do not invent a topic"))
        XCTAssertTrue(prompt.contains("leave the arrays empty"))
    }

    func testPromptAvoidsGuessingGenderAndPassesTheUsersNotes() async throws {
        XCTAssertTrue(MeetingSummarizer.systemPrompt(languages: ["sv"]).contains("Do not assume the gender"))
        XCTAssertFalse(MeetingSummarizer.systemPrompt(languages: ["sv"]).contains("user wrote these notes"))
        XCTAssertFalse(MeetingSummarizer.systemPrompt(languages: ["sv"], notes: "  \n ").contains("user wrote these notes"))

        let backend = CapturingSummaryBackend()
        _ = try await MeetingSummarizer(backend: backend).summarize(transcript: "hej", languages: ["sv"], notes: "The speaker is a man called Erik.")
        XCTAssertTrue(backend.capturedSystem?.contains("The speaker is a man called Erik.") ?? false)
        XCTAssertTrue(backend.capturedSystem?.contains("Treat them as correct") ?? false)
    }

    func testSystemPromptFallsBackToTranscriptLanguageWhenUnknown() async throws {
        let backend = CapturingSummaryBackend()
        _ = try await MeetingSummarizer(backend: backend).summarize(transcript: "hello", languages: [])
        XCTAssertTrue(backend.capturedSystem?.contains("same language as the transcript") ?? false)
    }
}

extension MeetingSummarizerTests {
    func testTranscriptTextHasOneTimestampedSpeakerLinePerSegment() {
        let text = MeetingSummarizer.transcriptText([
            TranscriptSegment(startTime: 5, endTime: 6, text: "Hej", speaker: "Speaker 1"),
            TranscriptSegment(startTime: 65, endTime: 70, text: "Tjena")
        ])
        XCTAssertEqual(text, "[00:05] Speaker 1: Hej\n[01:05] Tjena")
    }

    func testTranscriptTextUsesGivenSpeakerNames() {
        let text = MeetingSummarizer.transcriptText(
            [TranscriptSegment(startTime: 0, endTime: 1, text: "Hej", speaker: "Speaker 1"),
             TranscriptSegment(startTime: 1, endTime: 2, text: "Hallå", speaker: "Speaker 2")],
            names: ["Speaker 1": "Anna"]
        )
        XCTAssertEqual(text, "[00:00] Anna: Hej\n[00:01] Speaker 2: Hallå")
    }

    func testTranscriptTextCanStampLinesWithTheTimeOfDay() {
        let text = MeetingSummarizer.transcriptText(
            [TranscriptSegment(startTime: 600, endTime: 601, text: "Hej", speaker: "Speaker 1")]
        ) { _ in "14:32" }
        XCTAssertEqual(text, "[14:32] Speaker 1: Hej")
    }

    func testChunksSplitOnLineBoundaries() {
        XCTAssertEqual(MeetingSummarizer.chunks(of: "aaa\nbbb\nccc", limit: 7), ["aaa\nbbb", "ccc"])
        XCTAssertEqual(MeetingSummarizer.chunks(of: "aaaaaaaaaa", limit: 4), ["aaaaaaaaaa"], "one long line stays whole")
        XCTAssertEqual(MeetingSummarizer.chunks(of: "short", limit: 100), ["short"])
    }

    func testLongTranscriptIsSummarizedInPartsThenMerged() async throws {
        let backend = CountingSummaryBackend()
        let line = String(repeating: "x", count: 1_000)
        let transcript = Array(repeating: line, count: 90).joined(separator: "\n") // 90k characters: three parts
        _ = try await MeetingSummarizer(backend: backend).summarize(transcript: transcript)
        XCTAssertEqual(backend.systems.count, 4, "three parts and one merge")
        XCTAssertTrue(backend.systems.last?.contains("notes on consecutive parts") ?? false)
        XCTAssertFalse(backend.systems.first?.contains("notes on consecutive parts") ?? true)
    }
}

private final class CountingSummaryBackend: SummaryBackend, @unchecked Sendable {
    private(set) var systems: [String] = []
    func complete(system: String, transcript: String) async throws -> SummaryCompletion {
        systems.append(system)
        return SummaryCompletion(text: #"{"summary":"ok"}"#, disposition: "test")
    }
}

private final class CapturingSummaryBackend: SummaryBackend, @unchecked Sendable {
    private(set) var capturedSystem: String?

    func complete(system: String, transcript: String) async throws -> SummaryCompletion {
        capturedSystem = system
        return SummaryCompletion(text: #"{"summary":"ok"}"#, disposition: "test")
    }
}

private final class SmallWindowBackend: SummaryBackend, @unchecked Sendable {
    let maximumInputCharacters = 300
    private(set) var inputs: [String] = []

    func complete(system: String, transcript: String) async throws -> SummaryCompletion {
        inputs.append(transcript)
        return SummaryCompletion(text: #"{"summary":"part summary of some length"}"#, disposition: "test")
    }
}

extension MeetingSummarizerTests {
    func testSmallBackendGetsPartsAndMergesInGroupsThatFit() async throws {
        let backend = SmallWindowBackend()
        let transcript = (0..<40).map { "[00:\(String(format: "%02d", $0))] Speaker 1: line number \($0) of the recording" }.joined(separator: "\n")

        let result = try await MeetingSummarizer(backend: backend).summarize(transcript: transcript)

        XCTAssertEqual(result.summary.summary, "part summary of some length")
        XCTAssertTrue(backend.inputs.count > 3)
        let mergeInputs = backend.inputs.filter { $0.hasPrefix("Part ") }
        XCTAssertFalse(mergeInputs.isEmpty)
        XCTAssertTrue(backend.inputs.dropLast().allSatisfy { $0.count <= 300 }) // only the last merge may take all that is left
    }
}

private struct FixedReplyBackend: SummaryBackend {
    let reply: String
    func complete(system: String, transcript: String) async throws -> SummaryCompletion { SummaryCompletion(text: reply, disposition: "test") }
}

extension MeetingSummarizerTests {
    func testUnreadableJSONIsAnErrorNotASummary() async {
        // braces closed too early, as a small model wrote it
        let broken = #"{"title": "T", "summary": "S", "decisions": [{"decision": "D"}]}, "actionItems": []}"#
        do {
            _ = try await MeetingSummarizer(backend: FixedReplyBackend(reply: broken)).summarize(transcript: "hej")
            XCTFail("expected malformedOutput")
        } catch {
            XCTAssertEqual(error as? SummaryBackendError, .malformedOutput)
        }
    }

    func testPlainTextReplyIsStillASummary() async throws {
        let result = try await MeetingSummarizer(backend: FixedReplyBackend(reply: "A short plain answer.")).summarize(transcript: "hej")
        XCTAssertEqual(result.summary.summary, "A short plain answer.")
    }

    func testDecisionsAsObjectsAreReadAsText() async throws {
        let reply = #"{"summary":"S","decisions":[{"decision":"Ship Friday","who":"Erik"},"Book room"]}"#
        let result = try await MeetingSummarizer(backend: FixedReplyBackend(reply: reply)).summarize(transcript: "hej")
        XCTAssertEqual(result.summary.decisions, ["Ship Friday", "Book room"])
    }
}
