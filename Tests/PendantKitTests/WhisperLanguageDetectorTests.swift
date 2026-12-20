import Foundation
import XCTest
@testable import PendantKit

final class WhisperLanguageDetectorTests: XCTestCase {
    func testParsesWhisperDetectionLine() {
        let output = "whisper_init...\nwhisper_full_with_state: auto-detected language: sv (p = 0.918846)\n"
        XCTAssertEqual(WhisperLanguageDetector.parseDetection(output), .init(code: "sv", probability: 0.918846))
        XCTAssertNil(WhisperLanguageDetector.parseDetection("nothing here"))
    }

    func testOnlyAConfidentLanguageIsUsed() {
        func pick(_ code: String, _ p: Double) -> String? { WhisperLanguageDetector.choose(from: .init(code: code, probability: p)) }
        XCTAssertEqual(pick("sv", 0.92), "sv")
        XCTAssertEqual(pick("en", 0.61), "en")
        XCTAssertEqual(pick("ru", 0.99), "ru", "any language whisper knows")
        XCTAssertNil(pick("en", 0.49), "an unsure answer is no better than whisper's own guess")
        XCTAssertNil(WhisperLanguageDetector.choose(from: nil))
    }

    func testReadsOneAnswerForEachFileInOrder() {
        let output = "x: auto-detected language: ta (p = 0.81)\nx: auto-detected language: haw (p = 0.2)\n"
        XCTAssertEqual(WhisperLanguageDetector.parseDetections(output), [.init(code: "ta", probability: 0.81), .init(code: "haw", probability: 0.2)])
    }
}
