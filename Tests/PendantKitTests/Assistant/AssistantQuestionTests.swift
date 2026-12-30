import Foundation
import XCTest
@testable import PendantKit

final class AssistantQuestionTests: XCTestCase {
    private func piece(_ words: String..., isFinal: Bool) -> LivePiece {
        LivePiece(recognizer: LiveRecognizer(locale: "en-IN", languages: ["en"]), words: words.map { LiveWord(text: $0, start: 0, end: 0, confidence: 1) }, end: 0, isFinal: isFinal)
    }

    func testOpenTextIsReplacedAndFixedTextStays() {
        var question = AssistantQuestion()
        question.take(piece("Which", " tee", isFinal: false))
        XCTAssertEqual(question.text, "Which tee")
        question.take(piece("Which", " tea", isFinal: true))
        question.take(piece(" is", " good?", isFinal: false))
        XCTAssertEqual(question.text, "Which tea is good?")
    }

    func testTheEndOfAQuestion() {
        var hearing = AssistantHearing(at: 10)
        XCTAssertFalse(hearing.isOver(at: 17.9))
        XCTAssertTrue(hearing.isOver(at: 18))
        hearing.take("Which", at: 12)
        XCTAssertFalse(hearing.isOver(at: 13))
        hearing.take("Which", at: 13) // no new word
        XCTAssertTrue(hearing.isOver(at: 13.3))
        hearing.take("Which tea", at: 69.9)
        XCTAssertTrue(hearing.isOver(at: 70))
    }

    func testTheInstructionsHaveNoTimeAndTheQuestionHas() {
        XCTAssertFalse(AssistantInstructions.text(searchesWeb: true).contains("202"))
        XCTAssertEqual(AssistantInstructions.question("Hi", at: Date(timeIntervalSince1970: 1_800_000_000), in: TimeZone(identifier: "UTC")!), "[Friday 15 January 2027, 08:00, GMT. Form: written]\nHi")
    }
}
