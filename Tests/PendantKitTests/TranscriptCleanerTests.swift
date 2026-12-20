import Foundation
import XCTest
@testable import PendantKit
import Domain

final class TranscriptCleanerTests: XCTestCase {
    func testPromptNamesTheLanguageAndPassesTheNotes() {
        let prompt = TranscriptCleaner.systemPrompt(languages: ["sv"], notes: "Erik heter Lindberg.")
        XCTAssertTrue(prompt.contains("correct Swedish"))
        XCTAssertTrue(prompt.contains("Erik heter Lindberg."))
        XCTAssertFalse(TranscriptCleaner.systemPrompt(languages: [], notes: "  ").contains("user wrote these notes"))
    }

    func testAMixedTranscriptKeepsEachTurnInItsOwnLanguage() {
        let prompt = TranscriptCleaner.systemPrompt(languages: ["hi", "en"], notes: "")
        XCTAssertTrue(prompt.contains("Hindi and English"))
        XCTAssertTrue(prompt.contains("in the language it was spoken in"))
        XCTAssertFalse(prompt.contains("in correct Hindi"))
    }

    func testParseReadsTheFieldsOrFallsBackToTheWholeReply() {
        let piece = TranscriptCleaner.parse(#"{"notesLabel":"Anmärkningar","notes":["Rättade Motive."],"summary":"0:00 Erik: Hej."}"#)
        XCTAssertEqual(piece, .init(notesLabel: "Anmärkningar", notes: ["Rättade Motive."], turns: "0:00 Erik: Hej."))
        XCTAssertEqual(TranscriptCleaner.parse("```json\n{\"summary\":\"Hej.\"}\n```").turns, "Hej.")
        XCTAssertEqual(TranscriptCleaner.parse("Bara text."), .init(turns: "Bara text."))
    }

    func testAssembleLaysOutNotesRuleAndTurns() {
        let text = TranscriptCleaner.assemble([
            .init(notesLabel: "Anmärkningar", notes: ["Rättade Motive."], turns: "0:00 A: Hej."),
            .init(notesLabel: nil, notes: ["Oscar stavas med c."], turns: "20:00 B: Hej då.")
        ])
        XCTAssertEqual(text, "Anmärkningar: Rättade Motive. Oscar stavas med c.\n\n---\n\n0:00 A: Hej.\n\n20:00 B: Hej då.")
        XCTAssertEqual(TranscriptCleaner.assemble([.init(turns: "Bara text.")]), "Bara text.", "no notes, no rule")
    }

    func testLongTranscriptsGoInPiecesAndComeBackInOrder() async throws {
        let backend = EchoBackend()
        let line = String(repeating: "x", count: 1_000)
        let transcript = (0..<30).map { "[00:\(String(format: "%02d", $0))] \(line)" }.joined(separator: "\n") // ~31k characters
        var progress: [Int] = []
        let result = try await TranscriptCleaner(backend: backend).clean(transcript: transcript, languages: ["sv"], notes: nil) { done, total in
            XCTAssertEqual(total, 3)
            progress.append(done)
        }
        XCTAssertEqual(backend.pieces.count, 3)
        XCTAssertEqual(progress, [1, 2, 3])
        XCTAssertEqual(result.text.components(separatedBy: "\n\n").map { String($0.prefix(3)) }, ["Anm", "---", "P0:", "P1:", "P2:"])
        XCTAssertTrue(backend.pieces.joined(separator: "\n").contains("[00:00]") && backend.pieces.joined(separator: "\n").contains("[00:29]"))
    }
}

/// Answers each piece with "P<n>: …" in the JSON shape asked for.
private final class EchoBackend: SummaryBackend, @unchecked Sendable {
    private(set) var pieces: [String] = []
    func complete(system: String, transcript: String) async throws -> SummaryCompletion {
        let index = pieces.count
        pieces.append(transcript)
        return SummaryCompletion(text: #"{"title":"Ren text","notesLabel":"Anmärkningar","notes":["Rättat \#(index)."],"summary":"P\#(index): ren text"}"#, disposition: "test")
    }
}

extension TranscriptCleanerTests {
    func testParseAcceptsNotesAsStringAndTurnsAsList() {
        let fenced = TranscriptCleaner.parse("```json\n{\"notesLabel\":\"Anmärkningar\",\"notes\":\"\",\"summary\":\"09:00 Anna: Hej.\"}\n```")
        XCTAssertEqual(fenced.turns, "09:00 Anna: Hej.")
        XCTAssertEqual(fenced.notes, [])

        let list = TranscriptCleaner.parse(#"{"notes":"Rättade ett namn.","summary":["09:00 Anna: Hej.","09:01 Erik: Hallå."]}"#)
        XCTAssertEqual(list.turns, "09:00 Anna: Hej.\n\n09:01 Erik: Hallå.")
        XCTAssertEqual(list.notes, ["Rättade ett namn."])
    }
}
