import Foundation
import XCTest
@testable import PendantKit

final class LiveLinesTests: XCTestCase {
    private let origin = Date(timeIntervalSince1970: 1_800_000_000)
    private let main = LiveRecognizer(locale: "mul-IN", languages: ["en", "hi"])
    private let french = LiveRecognizer(locale: "fr-FR", languages: ["fr"])

    private func words(_ list: (String, Double, Double)..., confidence: Double = 0.9) -> [LiveWord] {
        list.map { LiveWord(text: $0.0, start: $0.1, end: $0.2, confidence: confidence) }
    }
    private func piece(_ recognizer: LiveRecognizer, _ words: [LiveWord], final: Bool = true, end: Double? = nil) -> LivePiece {
        LivePiece(recognizer: recognizer, words: words, end: end ?? words.last?.end ?? 0, isFinal: final)
    }
    private func texts(_ lines: [LiveLine]) -> [String] { lines.map(\.text) }

    /// The numbers come from Apple's engine: the pause of 0.7 s was a part of "what".
    func testAPauseInsideAWordTimeStartsALineBeforeThatWord() {
        var lines = LiveLines(origin: origin, recognizers: [main])
        lines.pause(8.0..<8.5)
        lines.take(piece(main, words(("kaam ", 7.38, 7.62), ("kiya ", 7.62, 7.92), ("what ", 7.92, 9.12), ("was ", 9.12, 9.30))))
        XCTAssertEqual(texts(lines.finished), ["kaam kiya", "what was"])
        XCTAssertEqual(lines.finished[1].start.timeIntervalSince(origin), 8.25, accuracy: 0.001, "not in the pause")
        XCTAssertNil(lines.finished[0].language, "the shared model does not say which language it heard")
    }

    /// Also from Apple's engine: at the end of a text, the pause after the last word is a part of that word.
    func testThePauseAfterTheLastWordDoesNotMoveTheWord() {
        var lines = LiveLines(origin: origin, recognizers: [main])
        lines.pause(4.22..<4.72)
        lines.take(piece(main, words(("your ", 2.76, 3.18), ("last ", 3.18, 3.48), ("project. ", 3.48, 4.86)), final: false))
        XCTAssertEqual(texts(lines.changing), ["your last project."])
        lines.take(piece(main, words(("your ", 2.76, 3.18), ("last ", 3.18, 3.48), ("project. ", 3.48, 4.86)), end: 4.92))
        lines.take(piece(main, words(("maine ", 5.16, 5.58)), final: false))
        XCTAssertEqual(texts(lines.finished), ["your last project."])
        XCTAssertEqual(texts(lines.changing), ["maine"])
    }

    func testChangingTextIsReplaced() {
        var lines = LiveLines(origin: origin, recognizers: [main])
        lines.take(piece(main, words(("I ", 0, 0.2), ("work ", 0.2, 0.5)), final: false))
        let id = lines.changing.first?.id
        lines.take(piece(main, words(("I ", 0, 0.2), ("worked ", 0.2, 0.6), ("on ", 0.6, 0.8)), final: false))
        XCTAssertEqual(texts(lines.changing), ["I worked on"])
        XCTAssertEqual(lines.changing.first?.id, id, "the line on the screen stays the same one")
        XCTAssertEqual(lines.finished, [])
        lines.take(piece(main, words(("I ", 0, 0.2), ("worked. ", 0.2, 0.7))))
        XCTAssertEqual(texts(lines.finished), ["I worked."])
        XCTAssertEqual(lines.finished.first?.id, id)
        XCTAssertEqual(lines.changing, [])
    }

    func testFinishedTextNeverChanges() {
        var lines = LiveLines(origin: origin, recognizers: [main])
        lines.take(piece(main, words(("One. ", 0, 1))))
        let before = lines.finished
        lines.take(piece(main, words(("late ", 0.5, 0.9), ("two ", 1, 2))))
        lines.pause(0.2..<0.7)
        XCTAssertEqual(Array(lines.finished.prefix(1)), before)
        XCTAssertEqual(texts(lines.finished), ["One.", "late two"], "a word that comes late is not lost")
    }

    func testALineWithoutAPauseEndsAfterThirtySeconds() {
        var lines = LiveLines(origin: origin, recognizers: [main])
        lines.take(piece(main, (0..<70).map { LiveWord(text: "w\($0) ", start: Double($0), end: Double($0 + 1), confidence: 1) }))
        XCTAssertEqual(lines.finished.map { $0.text.split(separator: " ").count }, [30, 30, 10])
        XCTAssertEqual(Set(lines.finished.map(\.id)).count, 3)
    }

    private func both(_ first: Double, _ second: Double, previous: LiveRecognizer? = nil, hint: [String]? = nil) -> LiveLine? {
        var lines = LiveLines(origin: origin, recognizers: [main, french])
        if let previous {
            lines.take(piece(previous, words(("before. ", 0, 1))))
            lines.take(piece(previous == main ? french : main, [], end: 1))
        }
        if let hint { lines.likelyLanguages = { _ in hint } }
        lines.take(piece(main, words(("jest ", 1, 2), confidence: first)))
        lines.take(piece(french, words(("j'ai ", 1, 2), confidence: second)))
        return lines.finished.last
    }

    func testTheHighestConfidenceWins() {
        XCTAssertEqual(both(0.3, 0.9)?.text, "j'ai")
        XCTAssertEqual(both(0.3, 0.9)?.language, "fr")
        XCTAssertEqual(both(0.9, 0.3)?.text, "jest")
    }

    func testASmallDifferenceKeepsTheRecognizer() {
        XCTAssertEqual(both(0.80, 0.85, previous: main)?.text, "jest")
        XCTAssertEqual(both(0.85, 0.80, previous: french)?.text, "j'ai")
        XCTAssertEqual(both(0.75, 0.85, previous: main)?.text, "j'ai", "0.1 is enough")
    }

    func testAHintDecidesASmallDifference() {
        XCTAssertEqual(both(0.80, 0.75, previous: main, hint: ["fr"])?.text, "j'ai")
        XCTAssertEqual(both(0.80, 0.60, previous: main, hint: ["fr"])?.text, "jest", "a clear difference is stronger")
        XCTAssertEqual(both(0.80, 0.85, previous: main, hint: [])?.text, "jest", "no hint")
    }

    func testARecognizerWithoutTextNeverWins() {
        var lines = LiveLines(origin: origin, recognizers: [main, french])
        lines.take(piece(french, words(("oui ", 0, 1), confidence: 0.2)))
        XCTAssertEqual(lines.finished, [], "the other one can still answer")
        XCTAssertEqual(texts(lines.changing), ["oui"])
        lines.take(piece(main, [], end: 1))
        XCTAssertEqual(texts(lines.finished), ["oui"])
    }

    func testARecognizerThatSaysNothingDoesNotHoldTheText() {
        var lines = LiveLines(origin: origin, recognizers: [main, french])
        lines.take(piece(main, words(("One. ", 0, 1))))
        lines.take(piece(main, words(("Two. ", 1, 10.9))))
        XCTAssertEqual(lines.finished, [])
        lines.take(piece(main, words(("Three. ", 10.9, 11.2))))
        XCTAssertEqual(texts(lines.finished), ["One."], "ten seconds later")
    }

    func testAGapIsALineOfItsOwn() {
        var lines = LiveLines(origin: origin, recognizers: [main])
        lines.gap(2..<6)
        lines.take(piece(main, words(("One ", 0, 1.9), ("two ", 1.9, 7))))
        XCTAssertEqual(lines.finished.map(\.isGap), [false, true, false])
        XCTAssertEqual(lines.finished[1].start, origin.addingTimeInterval(2))
        XCTAssertEqual(lines.finished[1].end, origin.addingTimeInterval(6))
        XCTAssertEqual(texts(lines.finished), ["One", "", "two"])
    }

    func testTheEndOfTheSessionFinishesAll() {
        var lines = LiveLines(origin: origin, recognizers: [main, french])
        lines.take(piece(main, words(("still ", 0, 1), ("open ", 1, 2)), final: false))
        lines.finish()
        XCTAssertEqual(texts(lines.finished), ["still open"])
        XCTAssertEqual(lines.changing, [])
    }

    func testTextWithoutWordsGivesNoLine() {
        var lines = LiveLines(origin: origin, recognizers: [main])
        lines.take(piece(main, words((" ", 0, 1), (". ", 1, 2))))
        XCTAssertEqual(lines.finished, [])
    }
}

final class PauseFinderTests: XCTestCase {
    private func noise(_ seconds: Double, _ level: Float) -> [Float] { (0..<Int(seconds * 16_000)).map { $0 % 2 == 0 ? level : -level } }

    func testHalfASecondOfSilenceIsAPause() {
        var finder = PauseFinder()
        XCTAssertEqual(finder.take(noise(2, 0.1) + noise(0.4, 0) + noise(1, 0.1), at: 0), [], "0.4 s is none")
        let found = finder.take(noise(0.7, 0) + noise(1, 0.1), at: 3.4)
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(found.first?.lowerBound ?? 0, 3.4, accuracy: 0.03)
        XCTAssertEqual(found.first?.upperBound ?? 0, 3.9, accuracy: 0.03)
    }

    func testAPauseOverTwoPiecesIsFoundOneTime() {
        var finder = PauseFinder()
        _ = finder.take(noise(1, 0.1), at: 0)
        XCTAssertEqual(finder.take(noise(0.3, 0), at: 1), [])
        XCTAssertEqual(finder.take(noise(0.3, 0), at: 1.3).count, 1)
        XCTAssertEqual(finder.take(noise(5, 0), at: 1.6), [])
    }

    func testSteadyNoiseUnderSpeech() {
        var finder = PauseFinder()
        XCTAssertEqual(finder.take(noise(3, 0.1) + noise(0.6, 0.01) + noise(3, 0.1) + noise(0.6, 0.01) + noise(1, 0.1), at: 0).count, 2)
    }
}
