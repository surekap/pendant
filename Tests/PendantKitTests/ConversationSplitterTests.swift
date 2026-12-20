import Domain
import Foundation
import XCTest
@testable import PendantKit

final class ConversationSplitterTests: XCTestCase {
    func testParseToleratesFencesProseAndBadEntries() {
        let fenced = "Sure!\n```json\n{\"boundaries\": [{\"segment\": 12, \"title\": \" Budget \"}, {\"segment\": 30}]}\n```"
        let parsed = ConversationSplitter.parse(fenced)
        XCTAssertEqual(parsed.map(\.segment), [12, 30])
        XCTAssertEqual(parsed.map(\.title), ["Budget", nil])
        XCTAssertTrue(ConversationSplitter.parse("no json here").isEmpty)
        XCTAssertTrue(ConversationSplitter.parse(#"{"boundaries": []}"#).isEmpty)
        XCTAssertTrue(ConversationSplitter.parse(#"{"summary": "x"}"#).isEmpty)
    }

    func testChunksOverlapAndCoverEveryLine() {
        let lines = (0..<10).map { _ in String(repeating: "x", count: 9) } // 10 characters with the newline
        let ranges = ConversationSplitter.chunks(of: lines, maximumCharacters: 40, overlap: 1)
        XCTAssertEqual(ranges, [0..<4, 3..<7, 6..<10])
        XCTAssertEqual(ConversationSplitter.chunks(of: lines, maximumCharacters: 10_000, overlap: 5), [0..<10])
        XCTAssertTrue(ConversationSplitter.chunks(of: [], maximumCharacters: 10, overlap: 1).isEmpty)
        // A single line longer than the limit still makes progress.
        XCTAssertEqual(ConversationSplitter.chunks(of: ["abcdefghij", "k"], maximumCharacters: 3, overlap: 0), [0..<1, 1..<2])
    }

    func testSuggestDropsOutOfRangeFirstLineAndCloseBoundaries() async throws {
        let segments = (0..<8).map { TranscriptSegment(startTime: Double($0) * 40, endTime: Double($0) * 40 + 30, text: "line \($0)") }
        let reply = #"{"boundaries": [{"segment": 0}, {"segment": 3, "title": "Standup"}, {"segment": 4, "title": "Too close"}, {"segment": 6}, {"segment": 99}]}"#
        let result = try await ConversationSplitter(backend: FixedBackend(reply: reply)).suggest(segments: segments, languages: [])
        XCTAssertEqual(result.suggestions.map(\.segmentIndex), [3, 6]) // 0 and 99 are invalid; 4 is only 40 s after 3
        XCTAssertEqual(result.suggestions[0].title, "Standup")
        XCTAssertEqual(result.suggestions[0].time, 120)
        XCTAssertEqual(result.suggestions[0].lineBefore, "line 2")
        XCTAssertEqual(result.suggestions[0].lineAfter, "line 3")
        XCTAssertEqual(result.disposition, "test")
    }

    func testSuggestSendsNumberedLinesAndMergesBoundariesFromEveryChunk() async throws {
        let segments = (0..<6).map { TranscriptSegment(startTime: Double($0) * 100, endTime: Double($0) * 100 + 10, text: "t\($0)") }
        let backend = ChunkBackend()
        let splitter = ConversationSplitter(backend: backend, maximumChunkCharacters: 40, overlapLines: 1, minimumGapSeconds: 0)
        let result = try await splitter.suggest(segments: segments, languages: ["sv"])
        XCTAssertTrue(backend.systems.allSatisfy { $0.contains("Swedish") })
        XCTAssertTrue(backend.transcripts[0].hasPrefix("[0] 0:00:00 t0"))
        XCTAssertGreaterThan(backend.transcripts.count, 1)
        // Each chunk reports its own last-but-one line as a boundary; all of them survive, once each.
        XCTAssertEqual(result.suggestions.map(\.segmentIndex), Array(Set(result.suggestions.map(\.segmentIndex))).sorted())
        XCTAssertFalse(result.suggestions.isEmpty)
    }
}

private struct FixedBackend: SummaryBackend {
    let reply: String
    func complete(system: String, transcript: String) async throws -> SummaryCompletion {
        SummaryCompletion(text: reply, disposition: "test")
    }
}

/// Answers every chunk with a boundary at the second line it was shown.
private final class ChunkBackend: SummaryBackend, @unchecked Sendable {
    private(set) var systems: [String] = []
    private(set) var transcripts: [String] = []

    func complete(system: String, transcript: String) async throws -> SummaryCompletion {
        systems.append(system)
        transcripts.append(transcript)
        let second = transcript.split(separator: "\n").dropFirst().first.flatMap { Int($0.dropFirst().prefix { $0 != "]" }) }
        return SummaryCompletion(text: #"{"boundaries": [{"segment": \#(second ?? 0)}]}"#, disposition: "test")
    }
}
