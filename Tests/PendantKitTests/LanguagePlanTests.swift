import XCTest
@testable import PendantKit

final class LanguagePlanTests: XCTestCase {
    private let mine = ["en", "hi", "ta", "te", "fr", "de"]
    private func heard(_ code: String, _ p: Double) -> WhisperLanguageDetector.Detection { .init(code: code, probability: p) }

    func testASureAnswerIsUsedWhicheverLanguageItIs() {
        XCTAssertEqual(LanguagePlan.choose(heard: heard("hi", 0.97), spoken: mine, scores: [:]), "hi")
        XCTAssertEqual(LanguagePlan.choose(heard: heard("sv", 0.9), spoken: mine, scores: ["en": 0.99]), "sv")
        XCTAssertFalse(LanguagePlan.needsComparison(heard: heard("sv", 0.9), spoken: mine))
        XCTAssertTrue(LanguagePlan.needsComparison(heard: heard("ta", 0.81), spoken: mine))
    }

    func testTheMeasuredPieces() {
        // Telugu that was heard as Tamil; Hindi and Tamil that were heard right, with a close second.
        XCTAssertEqual(LanguagePlan.choose(heard: heard("ta", 0.81), spoken: mine, scores: ["te": 0.94, "ta": 0.82]), "te")
        XCTAssertEqual(LanguagePlan.choose(heard: heard("hi", 0.81), spoken: mine, scores: ["hi": 0.94, "ta": 0.95]), "hi")
        XCTAssertEqual(LanguagePlan.choose(heard: heard("ta", 0.81), spoken: mine, scores: ["ta": 0.91, "te": 0.89]), "ta")
    }

    func testAnotherLanguageWinsByFiveHundredthsOrMore() {
        XCTAssertEqual(LanguagePlan.choose(heard: heard("hi", 0.5), spoken: mine, scores: ["hi": 0.89, "en": 0.94]), "en")
        XCTAssertEqual(LanguagePlan.choose(heard: heard("hi", 0.5), spoken: mine, scores: ["hi": 0.90, "en": 0.94]), "hi")
    }

    func testAnUnsureLanguageThatTheUserDoesNotSpeakGivesWayToTheBestOfTheirs() {
        XCTAssertEqual(LanguagePlan.choose(heard: heard("ml", 0.89), spoken: mine, scores: ["ta": 0.6, "te": 0.61]), "te")
        XCTAssertEqual(LanguagePlan.choose(heard: heard("ml", 0.4), spoken: ["fr"], scores: [:]), "fr", "nothing to compare")
        XCTAssertFalse(LanguagePlan.needsComparison(heard: heard("ml", 0.4), spoken: ["fr"]))
        XCTAssertEqual(LanguagePlan.choose(heard: heard("ml", 0.4), spoken: [], scores: [:]), "ml")
    }

    func testAPieceWithNoWordsInAnyLanguageHasNoLanguage() {
        XCTAssertNil(LanguagePlan.choose(heard: heard("en", 0.5), spoken: mine, scores: [:]))
    }

    // MARK: score

    private func json(_ tokens: [(String, Double)]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["transcription": [["text": "", "tokens": tokens.map { ["text": $0.0, "p": $0.1] as [String: Any] }]]])
    }

    func testTheScoreIsTheGeometricMeanOfTheSpokenTokens() throws {
        XCTAssertEqual(try XCTUnwrap(LanguagePlan.score(ofFullJSON: json([("[_BEG_]", 0.01), (" कल", 0.9), (" सुबह", 0.4), ("[_TT_300]", 0.02)]))), 0.6, accuracy: 0.0001)
    }

    func testInventedTextHasNoScore() throws {
        XCTAssertNil(try LanguagePlan.score(ofFullJSON: json([])))
        XCTAssertNil(try LanguagePlan.score(ofFullJSON: json([("...", 0.71)])), "no letters")
        XCTAssertNil(try LanguagePlan.score(ofFullJSON: json([(" *", 0.98), (" Musik", 0.98), (" *", 0.98)])))
        XCTAssertNil(try LanguagePlan.score(ofFullJSON: json([(" [", 0.9), ("BLANK", 0.9), ("_AUDIO]", 0.9)])))
        XCTAssertNil(try LanguagePlan.score(ofFullJSON: json([(" చి", 0.8)] + [(String, Double)](repeating: ("ందా", 0.99), count: 60))), "a loop")
        XCTAssertThrowsError(try LanguagePlan.score(ofFullJSON: Data("{".utf8)))
    }

    /// whisper.cpp cuts a letter of an Indian script over two tokens, which is not valid UTF-8 by itself.
    func testTokensWithHalfALetterAreRead() throws {
        var data = Data(#"{"transcription":[{"text":" a","tokens":[{"text":" a","p":0.5},{"text":""#.utf8)
        data.append(contentsOf: [0xE0, 0xB0])
        data.append(Data(#"","p":0.5}]}]}"#.utf8))
        XCTAssertEqual(try XCTUnwrap(LanguagePlan.score(ofFullJSON: data)), 0.5, accuracy: 0.0001)
    }

    // MARK: runs

    private func pieces(_ times: [(TimeInterval, TimeInterval)]) -> [SpeechPiece] { times.map { SpeechPiece(start: $0.0, end: $0.1, speech: $0.1 - $0.0) } }

    func testNeighboursWithOneLanguageAreOneRun() {
        let runs = LanguagePlan.runs(pieces: pieces([(0, 5), (5, 9), (9, 14), (14, 20)]), languages: ["en", "en", "hi", "en"], from: 0, to: 20)
        XCTAssertEqual(runs, [.init(start: 0, end: 9, language: "en"), .init(start: 9, end: 14, language: "hi"), .init(start: 14, end: 20, language: "en")])
    }

    func testOneLanguageIsOneRunOverEverythingAlsoTheSilence() {
        let runs = LanguagePlan.runs(pieces: pieces([(3, 5), (60, 90)]), languages: ["hi", "hi"], from: 0, to: 120)
        XCTAssertEqual(runs, [.init(start: 0, end: 120, language: "hi")])
    }

    func testAPieceWithoutALanguageGoesWithItsNeighbour() {
        let three = pieces([(0, 5), (5, 9), (9, 14)])
        XCTAssertEqual(LanguagePlan.runs(pieces: three, languages: ["en", nil, "en"], from: 0, to: 14).map(\.language), ["en"])
        XCTAssertEqual(LanguagePlan.runs(pieces: three, languages: [nil, "hi", "en"], from: 0, to: 14),
                       [.init(start: 0, end: 9, language: "hi"), .init(start: 9, end: 14, language: "en")])
        XCTAssertEqual(LanguagePlan.runs(pieces: three, languages: [nil, nil, nil], from: 0, to: 14), [.init(start: 0, end: 14, language: nil)])
        XCTAssertEqual(LanguagePlan.runs(pieces: [], languages: [], from: 2, to: 14), [.init(start: 2, end: 14, language: nil)])
    }

    func testRunsMeetInTheMiddleOfAShortSilenceAndTakeHalfASecondOfALongOne() {
        let runs = LanguagePlan.runs(pieces: pieces([(0, 5), (5.6, 9), (39, 45)]), languages: ["en", "hi", "en"], from: 0, to: 50)
        XCTAssertEqual(runs.count, 3)
        XCTAssertEqual(runs[0].end, 5.3, accuracy: 0.0001)
        XCTAssertEqual(runs[1].start, 5.3, accuracy: 0.0001)
        XCTAssertEqual(runs[1].end, 9.5, accuracy: 0.0001)
        XCTAssertEqual(runs[2].start, 38.5, accuracy: 0.0001)
        XCTAssertEqual(runs[2].end, 45.5, accuracy: 0.0001)
    }
}
