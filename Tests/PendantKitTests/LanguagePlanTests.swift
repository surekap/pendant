import Domain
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

    func testWithoutChosenLanguagesWhispersAnswerStands() {
        for code in ["ja", "en", "ur"] {
            XCTAssertFalse(LanguagePlan.needsComparison(heard: heard(code, 0.4), spoken: []))
            XCTAssertEqual(LanguagePlan.choose(heard: heard(code, 0.4), spoken: [], scores: [:]), code)
        }
    }

    // MARK: close relatives of a chosen language

    /// Reproduced: Hindi was heard as Urdu (0.55), and Tamil won by 0.01.
    func testUrduIsHindiForSomebodyWhoSpeaksHindiAndNotUrdu() {
        XCTAssertEqual(LanguagePlan.choose(heard: heard("ur", 0.55), spoken: mine, scores: ["hi": 0.94, "ta": 0.95]), "hi")
        XCTAssertEqual(LanguagePlan.choose(heard: heard("ur", 0.97), spoken: mine, scores: [:]), "hi", "also when whisper is sure")
        XCTAssertFalse(LanguagePlan.needsComparison(heard: heard("ur", 0.97), spoken: mine))
        XCTAssertEqual(LanguagePlan.choose(heard: heard("ur", 0.97), spoken: ["en", "ur", "hi"], scores: [:]), "ur")
        XCTAssertEqual(LanguagePlan.choose(heard: heard("ur", 0.97), spoken: ["en"], scores: [:]), "ur")
    }

    func testOtherRelativesGetTheMarginOnlyWhenWhisperIsUnsure() {
        for code in ["ne", "mr", "pa"] {
            XCTAssertEqual(LanguagePlan.choose(heard: heard(code, 0.6), spoken: mine, scores: ["hi": 0.90, "ta": 0.94]), "hi")
            XCTAssertEqual(LanguagePlan.choose(heard: heard(code, 0.95), spoken: mine, scores: [:]), code)
        }
        XCTAssertEqual(LanguagePlan.choose(heard: heard("kn", 0.6), spoken: mine, scores: ["te": 0.90, "ta": 0.80, "hi": 0.94]), "te", "the relative that fits best")
        XCTAssertEqual(LanguagePlan.choose(heard: heard("ml", 0.6), spoken: mine, scores: ["te": 0.80, "ta": 0.90, "hi": 0.94]), "ta")
        XCTAssertEqual(LanguagePlan.choose(heard: heard("kn", 0.6), spoken: mine, scores: ["te": 0.80, "ta": 0.70, "hi": 0.94]), "hi")
    }

    func testWhatIsComparedAndInWhichOrder() {
        func steps(_ code: String, _ spoken: [String]? = nil) -> [[String]] {
            let order = LanguagePlan.comparison(heard: heard(code, 0.6), spoken: spoken ?? mine)
            return [order.first, order.others]
        }
        XCTAssertEqual(steps("ta"), [["ta"], ["en", "hi", "te"]], "an Indian language: the Indian ones and English")
        XCTAssertEqual(steps("ur"), [["hi"], ["en", "ta", "te"]])
        XCTAssertEqual(steps("kn"), [["te", "ta"], ["en", "hi"]])
        XCTAssertEqual(steps("de"), [["de"], ["en", "hi", "ta", "te", "fr"]])
        XCTAssertEqual(steps("nl"), [[], ["en", "hi", "ta", "te", "fr", "de"]])
        XCTAssertEqual(steps("hi", ["fr", "de"]), [[], ["fr", "de"]], "none of the user's languages is Indian")
        XCTAssertTrue(LanguagePlan.isEnough(0.95))
        XCTAssertFalse(LanguagePlan.isEnough(0.94))
        XCTAssertFalse(LanguagePlan.isEnough(nil))
    }

    // MARK: what is compared

    /// Reproduced with Hindi and Telugu in turn, both heard as Hindi: compared together, one language won for both.
    func testEveryUnsurePieceIsComparedOnItsOwn() {
        let four = [SpeechPiece(start: 0, end: 2, speech: 2), SpeechPiece(start: 2, end: 4, speech: 2), SpeechPiece(start: 4, end: 6, speech: 0.1), SpeechPiece(start: 6, end: 8, speech: 2)]
        XCTAssertEqual(LanguagePlan.unsure(pieces: four, heard: [heard("hi", 0.8), heard("hi", 0.7), heard("hi", 0.5), heard("en", 0.99)], spoken: mine), [0, 1], "not noise, and not a sure piece")
    }

    func testOneSureAnswerForSoundWithoutSpeechDoesNotCutARecording() {
        let three = [SpeechPiece(start: 0, end: 5, speech: 5), SpeechPiece(start: 5, end: 9, speech: 0.1), SpeechPiece(start: 9, end: 14, speech: 5)]
        XCTAssertEqual(LanguagePlan.withoutNoise(["hi", "fr", "hi"], pieces: three), ["hi", nil, "hi"])
        XCTAssertEqual(LanguagePlan.withoutNoise(["hi", "fr", "en"], pieces: three), ["hi", "fr", "en"])
        let spoken = three.map { SpeechPiece(start: $0.start, end: $0.end, speech: 4) }
        XCTAssertEqual(LanguagePlan.withoutNoise(["hi", "fr", "hi"], pieces: spoken), ["hi", "fr", "hi"], "a short sentence in another language")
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

    /// Measured on English, Hindi, English: as German 0.953 with the Hindi left out, as English 0.823 with all of it.
    func testSpeechWithoutTextCountsAgainstALanguage() throws {
        func reply(_ lines: [(Int, Int, Double)]) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["transcription": lines.map {
                ["text": " word", "offsets": ["from": $0.0, "to": $0.1], "tokens": [["text": " word", "p": $0.2]]] as [String: Any]
            }])
        }
        let voices = [0.0..<1.6, 2.2..<3.2, 3.9..<5.4]
        let german = try XCTUnwrap(LanguagePlan.score(ofFullJSON: reply([(0, 1_580, 0.953), (3_260, 5_400, 0.953)]), voices: voices))
        let english = try XCTUnwrap(LanguagePlan.score(ofFullJSON: reply([(0, 1_900, 0.823), (1_900, 3_300, 0.823), (3_300, 5_400, 0.823)]), voices: voices))
        XCTAssertEqual(english, 0.823, accuracy: 0.0001)
        XCTAssertGreaterThan(english - german, 0.05)
        // whisper's times are rough: a line that is a little short still has the whole sentence.
        XCTAssertEqual(try XCTUnwrap(LanguagePlan.score(ofFullJSON: reply([(0, 900, 0.9)]), voices: [0.2..<1.5])), 0.9, accuracy: 0.0001)
    }

    /// Measured on 12 s of a tune: "Thank you." People say ten letters or more in a second.
    func testTwoWordsForALongSoundAreNoSpeech() throws {
        func score(_ text: String, seconds: Double) throws -> Double? {
            try LanguagePlan.score(ofFullJSON: JSONSerialization.data(withJSONObject: ["transcription": [["text": text, "offsets": ["from": 0, "to": Int(seconds * 1000)], "tokens": [["text": text, "p": 0.9]]]]]), voices: [0..<seconds])
        }
        XCTAssertNil(try score(" Thank you.", seconds: 11.8))
        XCTAssertNotNil(try score(" Thank you.", seconds: 2))
        XCTAssertNotNil(try score(" ठीक है", seconds: 1.5))
    }

    func testInventedTextHasNoScore() throws {
        let credit = try JSONSerialization.data(withJSONObject: ["transcription": [["text": " Sous-titrage ST' 501", "tokens": [["text": " Sous-titrage ST' 501", "p": 0.9]]]]])
        XCTAssertNil(try LanguagePlan.score(ofFullJSON: credit))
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

    // MARK: a few seconds in a language the user does not speak

    private func strays(_ languages: [String?], _ times: [(TimeInterval, TimeInterval)], spoken: [String] = ["en", "hi"]) -> [String?] {
        LanguagePlan.withoutStrays(languages, pieces: pieces(times), spoken: spoken)
    }

    /// Reproduced: "Where did you order it from?" was heard as Icelandic (0.99) and written in Icelandic.
    func testAShortStrangerGetsTheLanguageAroundIt() {
        XCTAssertEqual(strays(["en", "is", "en"], [(0, 20), (20, 23.3), (23.3, 40)]), ["en", "en", "en"])
        XCTAssertEqual(strays(["en", "is", "pt", "hi"], [(0, 20), (20, 23), (25, 27), (27, 40)]), ["en", "en", "hi", "hi"], "the nearer one")
        XCTAssertEqual(strays(["is", nil, "hi"], [(0, 3), (3, 4), (4, 40)]), ["hi", nil, "hi"], "at the start")
        XCTAssertEqual(strays(["en", "mr", "en"], [(0, 20), (20, 23), (23, 40)]), ["en", "hi", "en"], "a close relative of a chosen language")
    }

    func testALanguageThatIsReallySpokenStays() {
        XCTAssertEqual(strays(["en", "sv", "en"], [(0, 20), (20, 30), (30, 40)]), ["en", "sv", "en"], "ten seconds")
        XCTAssertEqual(strays(["en", "sv", "en", "sv"], [(0, 5), (5, 11), (11, 15), (15, 21)]), ["en", "sv", "en", "sv"], "ten seconds in all")
        XCTAssertEqual(strays(["is", nil], [(0, 3), (3, 6)]), ["is", nil], "no neighbour in a chosen language")
        XCTAssertEqual(strays(["en", "is", "en"], [(0, 20), (20, 23), (23, 40)], spoken: []), ["en", "is", "en"], "no chosen languages")
        XCTAssertEqual(strays(["en", "hi", "en"], [(0, 20), (20, 23), (23, 40)]), ["en", "hi", "en"], "a chosen language")
    }

    func testALoopIsRecognised() {
        func loop(_ text: String, _ seconds: TimeInterval = 5) -> Bool { LanguagePlan.isLoop(.init(startTime: 0, endTime: seconds, text: text)) }
        XCTAssertTrue(loop(String(repeating: "और फिर ", count: 12)))
        XCTAssertTrue(loop("So " + String(repeating: "I don't know, ", count: 6)))
        XCTAssertTrue(loop("చి" + String(repeating: "ందా", count: 40)))
        XCTAssertTrue(loop("ठीक है", 20), "what is left of a loop over many lines")
        XCTAssertFalse(loop("हाँ हाँ हाँ हाँ"))
        XCTAssertFalse(loop("No, no, no, no, no, that is not what I said."))
        XCTAssertFalse(loop("Where did you order it from?"))
        XCTAssertFalse(loop("OK", 3))
    }

    func testOnlyAStrayPieceWithALoopOrWithoutTextIsWrittenAgain() {
        let times = pieces([(0, 12), (12, 15), (15, 20), (20, 32)])
        func again(_ lines: [(TimeInterval, TimeInterval, String)]) -> (pieces: [Int], lines: Set<Int>) {
            LanguagePlan.toRewrite(changed: [1], pieces: times, lines: lines.map { .init(startTime: $0.0, endTime: $0.1, text: $0.2) })
        }
        let loop = String(repeating: "and then ", count: 20), other = (20.0, 32.0, "Something else here")
        XCTAssertEqual(again([(0, 12, "Hello there"), (12, 15, "Where is it?"), (15, 20, "Here"), other]).pieces, [])
        XCTAssertEqual(again([(0, 15, "Hello there, where is it?"), (15, 20, "Here"), other]).pieces, [], "one line over two pieces")
        XCTAssertEqual(again([(0, 12, loop), (12, 15, "Where is it?"), (15, 20, "Here"), other]).pieces, [], "a loop somewhere else is not our business")
        XCTAssertEqual(again([(0, 12.3, "Hello there"), (15, 20, "Here"), other]).pieces, [1], "a line that ends a little late is not its text")
        let spilled = again([(0, 12, "Hello there"), (12, 18, loop), (18, 20, "Here"), other])
        XCTAssertEqual(spilled.pieces, [1, 2], "the sound under the loop too")
        XCTAssertEqual(spilled.lines, [1, 2], "and the other line there, or its text would be there twice")
    }

    /// Whisper invents text for a cough or a chair in every language, so no text is right there. A loop always has to go.
    func testAStrayPieceWithHardlyAnySpeechMayStayEmpty() {
        func again(_ speech: TimeInterval, _ text: String?) -> [Int] {
            let times = [SpeechPiece(start: 0, end: 12, speech: 10), SpeechPiece(start: 12, end: 15, speech: speech)]
            let lines = [(0.0, 12.0, "Hello there, how are you?")] + (text.map { [(12.0, 15.0, $0)] } ?? [])
            return LanguagePlan.toRewrite(changed: [1], pieces: times, lines: lines.map { .init(startTime: $0.0, endTime: $0.1, text: $0.2) }).pieces
        }
        XCTAssertEqual(again(0.4, nil), [])
        XCTAssertEqual(again(0.5, nil), [1])
        XCTAssertEqual(again(0.4, String(repeating: "and then ", count: 20)), [1])
    }

    func testTheRunsForSomePiecesKeepTheLanguageAroundThem() {
        let times = pieces([(0, 12), (12, 15), (15, 20), (30, 42), (42, 45)])
        let runs = LanguagePlan.runs(for: [1, 2, 4], pieces: times, languages: ["en", "is", nil, "hi", "pt"], from: 0, to: 60)
        XCTAssertEqual(runs, [LanguageRun(start: 12, end: 20.5, language: "is"), LanguageRun(start: 42, end: 45.5, language: "pt")])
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
