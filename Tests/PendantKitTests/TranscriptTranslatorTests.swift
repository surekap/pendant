import Domain
import Foundation
import XCTest
@testable import PendantKit

final class TranscriptTranslatorTests: XCTestCase {
    private func segments(_ texts: [String]) -> [TranscriptSegment] {
        texts.enumerated().map { TranscriptSegment(startTime: Double($0.offset) * 10, endTime: Double($0.offset) * 10 + 5, text: $0.element) }
    }

    func testTranslatesARangeAndSendsNumberedLinesWithTheSourceLanguage() async throws {
        let backend = Recording(reply: #"{"lines": [{"n": 1, "text": "Hello"}, {"n": 2, "text": "How are you?"}, {"n": 9, "text": "stray"}]}"#)
        let source = segments(["ignored", "Hej", "Hur mår du?"])
        let result = try await TranscriptTranslator(backend: backend).translate(source, in: 1..<3, languages: ["sv"])
        XCTAssertEqual(result.texts, [1: "Hello", 2: "How are you?"], "lines outside the asked range are dropped")
        XCTAssertEqual(backend.lastTranscript, "[1] Hej\n[2] Hur mår du?")
        XCTAssertTrue(backend.lastSystem?.contains("Swedish") ?? false)
    }

    func testAssembleKeepsTimingAndFallsBackToTheOriginalForMissingLines() {
        let source = segments(["Hej", "Tack", "Hejdå"])
        let result = TranscriptTranslator.assemble(original: source, translations: [0: "Hello", 2: "  Goodbye "])
        XCTAssertEqual(result.segments.map(\.text), ["Hello", "Tack", "Goodbye"])
        XCTAssertEqual(result.missing, 1)
        XCTAssertEqual(result.segments.map(\.startTime), source.map(\.startTime))
        XCTAssertEqual(result.segments.map(\.id), source.map(\.id))
    }

    func testTranslatedLinesAreEnglishAndAnEnglishLineThatIsNotSentBackIsNotMissing() {
        let source = [TranscriptSegment(startTime: 0, endTime: 1, text: "Good morning", language: "en"),
                      TranscriptSegment(startTime: 1, endTime: 2, text: "नमस्ते", language: "hi"),
                      TranscriptSegment(startTime: 2, endTime: 3, text: "நாளை", language: "ta")]
        let result = TranscriptTranslator.assemble(original: source, translations: [1: "Hello"])
        XCTAssertEqual(result.segments.map(\.text), ["Good morning", "Hello", "நாளை"])
        XCTAssertEqual(result.segments.map(\.language), ["en", "en", "ta"])
        XCTAssertEqual(result.missing, 1, "only the Tamil line")
    }

    func testThePromptNamesEveryLanguage() {
        let prompt = TranscriptTranslator.systemPrompt(languages: ["hi", "en", "ta"])
        for name in ["Hindi", "English", "Tamil"] { XCTAssertTrue(prompt.contains(name)) }
    }

    func testParseToleratesFencesAndBadReplies() {
        XCTAssertEqual(TranscriptTranslator.parse("```json\n{\"lines\": [{\"n\": 3, \"text\": \"x\"}]}\n```"), [3: "x"])
        XCTAssertEqual(TranscriptTranslator.parse("sorry, I can't"), [:])
        XCTAssertEqual(TranscriptTranslator.parse(#"{"lines": [{"n": 1, "text": "a"}, {"n": 1, "text": "b"}]}"#), [1: "a"])
    }

    func testLongTranscriptsAreSplitIntoRequestsThatCoverEveryLine() {
        let source = segments((0..<50).map { _ in String(repeating: "x", count: 99) })
        let ranges = TranscriptTranslator.chunks(of: source, maximumCharacters: 1_000)
        XCTAssertGreaterThan(ranges.count, 1)
        XCTAssertEqual(ranges.flatMap { Array($0) }, Array(0..<50))
    }
}

private final class Recording: SummaryBackend, @unchecked Sendable {
    let reply: String
    private(set) var lastSystem: String?
    private(set) var lastTranscript: String?
    init(reply: String) { self.reply = reply }
    func complete(system: String, transcript: String) async throws -> SummaryCompletion {
        lastSystem = system
        lastTranscript = transcript
        return SummaryCompletion(text: reply, disposition: "test")
    }
}
