import XCTest
@testable import Domain

final class VoicePrintTests: XCTestCase {
    private func recording(names: [String: String], prints: [String: [Float]], guessed: Set<String> = []) -> LibraryRecording {
        LibraryRecording(title: "t", source: .systemAudio, speakerNames: names, speakerPrints: prints, guessedSpeakerLabels: guessed)
    }

    func testGuessMatchesCloseVoiceAndRejectsFarOne() {
        let people = ["Anna": [1, 0, 0] as [Float], "Bo": [0, 1, 0]]
        let guesses = VoicePrints.guessNames(prints: ["Speaker 1": [0.9, 0.1, 0], "Speaker 2": [0, 0, 1]], people: people)
        XCTAssertEqual(guesses, ["Speaker 1": "Anna"])
    }

    func testGuessNeverUsesOneNameTwice() {
        let people = ["Anna": [1, 0, 0] as [Float]]
        let guesses = VoicePrints.guessNames(prints: ["Speaker 1": [1, 0.05, 0], "Speaker 2": [1, 0.3, 0]], people: people)
        XCTAssertEqual(guesses, ["Speaker 1": "Anna"])
    }

    func testAGuessNeedsAClearLeadOverTheSecondBestPerson() {
        // The similarity to each person is the number in that person's place.
        func guess(_ anna: Float, _ bo: Float) -> [String: String] {
            VoicePrints.guessNames(prints: ["Speaker 1": [anna, bo, (1 - anna * anna - bo * bo).squareRoot()]], people: ["Anna": [1, 0, 0], "Bo": [0, 1, 0]])
        }
        XCTAssertEqual(guess(0.78, 0.60), ["Speaker 1": "Anna"])
        // Two voices with similarity 0.8 to each other, and a voice between them.
        let close: [String: [Float]] = ["Anna": [1, 0], "Bo": [0.8, 0.6]]
        func between(_ degrees: Float) -> [String: String] {
            VoicePrints.guessNames(prints: ["Speaker 1": [cos(degrees * .pi / 180), sin(degrees * .pi / 180)]], people: close)
        }
        XCTAssertEqual(between(17), [:], "0.956 and 0.981: too close to tell")
        XCTAssertEqual(between(3), ["Speaker 1": "Anna"], "0.999 and 0.863")
        XCTAssertEqual(between(34), ["Speaker 1": "Bo"], "0.829 and 0.999")
    }

    func testAVoiceWhoseBestNameIsTakenGetsNoOtherName() {
        let people = ["Anna": [1, 0] as [Float], "Bo": [0.8, 0.6]]
        let guesses = VoicePrints.guessNames(prints: ["Speaker 1": [1, 0], "Speaker 2": [1, 0.05]], people: people)
        XCTAssertEqual(guesses, ["Speaker 1": "Anna"])
    }

    func testPeopleIgnoreGuessedAndUnnamedVoices() {
        let confirmed = recording(names: ["Speaker 1": "Anna"], prints: ["Speaker 1": [2, 0, 0]])
        let guessed = recording(names: ["Speaker 1": "Bo"], prints: ["Speaker 1": [0, 1, 0]], guessed: ["Speaker 1"])
        let unnamed = recording(names: [:], prints: ["Speaker 1": [0, 0, 1]])
        let people = VoicePrints.people(in: [confirmed, guessed, unnamed])
        XCTAssertEqual(Set(people.keys), ["Anna"])
        XCTAssertEqual(people["Anna"]?[0] ?? 0, 1, accuracy: 0.001)
    }

    func testLabelsForSpansFollowMostOverlap() {
        let lines = [TranscriptSegment(startTime: 0, endTime: 4, text: "a", speaker: "Speaker 2"),
                     TranscriptSegment(startTime: 4, endTime: 5, text: "b", speaker: "Speaker 1")]
        let spans = [SpeakerSpan(id: "S1", start: 0, end: 4.5), SpeakerSpan(id: "S2", start: 4.5, end: 5)]
        XCTAssertEqual(lines.labels(for: spans), ["S1": "Speaker 2", "S2": "Speaker 1"])
    }

    func testOldRecordingJSONDecodesWithoutPrints() throws {
        let original = recording(names: ["Speaker 1": "Anna"], prints: ["Speaker 1": [1, 2]], guessed: ["Speaker 1"])
        let encoded = try JSONEncoder().encode(original)
        var json = try JSONSerialization.jsonObject(with: encoded) as! [String: Any]
        json["speakerPrints"] = nil
        json["guessedSpeakerLabels"] = nil
        let decoded = try JSONDecoder().decode(LibraryRecording.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertTrue(decoded.speakerPrints.isEmpty)
        XCTAssertTrue(decoded.guessedSpeakerLabels.isEmpty)
    }
}
