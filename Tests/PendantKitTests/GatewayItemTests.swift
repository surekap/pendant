import Domain
import Foundation
import XCTest
@testable import PendantKit

final class GatewayItemTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_798_000_000)
    private var now: Date { start.addingTimeInterval(86_400) }
    private let all = Set(GatewayScope.allCases)

    private func recording(_ change: (inout LibraryRecording) -> Void = { _ in }) -> LibraryRecording {
        let hidden = TranscriptSegment(startTime: 14, endTime: 15, text: "A secret", speaker: "Speaker 1")
        var recording = LibraryRecording(
            title: "Garden planning", source: .pendant(deviceName: "Pendant"), mediaRelativePath: "PendantAudio/a.wav.export/audio.wav",
            startedAt: start, endedAt: start.addingTimeInterval(7_200), createdAt: start, processingState: .ready, tags: ["Garden"],
            transcriptSegments: [TranscriptSegment(startTime: 11.2, endTime: 14.2, text: " I will order the hose. ", speaker: "Speaker 1", language: "en"),
                                 TranscriptSegment(startTime: 2, endTime: 3, text: "Haan", speaker: "Speaker 2", language: "hi"),
                                 TranscriptSegment(startTime: 5, endTime: 6, text: "Yes"), TranscriptSegment(startTime: 7, endTime: 8, text: "  "), hidden],
            speakerNames: ["Speaker 1": "Dev", "Speaker 2": "Mira"], guessedSpeakerLabels: ["Speaker 2"], hiddenSegmentIDs: [hidden.id],
            clockAnchors: [ClockAnchor(audioOffset: 0, wallTime: start), ClockAnchor(audioOffset: 10, wallTime: start.addingTimeInterval(100))],
            language: "en", audioChangedAt: start)
        change(&recording)
        return recording
    }

    private func item(_ recording: LibraryRecording, owner: String? = nil, mergedFrom: [UUID] = [], now: Date? = nil) -> GatewayItem {
        .make(recording, owner: OwnerProfile(name: owner), mergedFrom: mergedFrom, pendantDeviceID: "pendant-1", macDeviceID: "mac-1", now: now ?? self.now)
    }

    private func json(_ item: GatewayItem, _ scopes: Set<GatewayScope>? = nil) throws -> [String: Any] {
        let data = try item.json(scopes: scopes ?? all, revision: 7, changedAt: start)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testEachFieldOfTheContract() throws {
        let from = UUID()
        let recording = recording {
            $0.notes = "Mine"
            $0.generatedArtifacts = [LibraryGeneratedArtifact(kind: "summary · x", text: "S", createdAt: start)]
            $0.decisions = ["D"]
            $0.openQuestions = ["Q"]
            $0.actionItems = [ActionItem(text: "Order", owner: "Dev", state: .completed)]
        }
        let made = try json(item(recording, owner: "Dev", mergedFrom: [from]))
        XCTAssertEqual(Set(made.keys), ["schema", "id", "revision", "changedAt", "state", "source", "startedAt", "endedAt", "clockUncertaintySeconds",
                                        "title", "tags", "languages", "mergedFrom", "transcript", "summary", "notes", "audio"])
        XCTAssertEqual(made["schema"] as? Int, 2)
        XCTAssertEqual(made["id"] as? String, recording.id.uuidString)
        XCTAssertEqual(made["revision"] as? Int, 7)
        XCTAssertEqual(made["changedAt"] as? String, start.ISO8601Format())
        XCTAssertEqual(made["state"] as? String, "ready")
        XCTAssertEqual(made["source"] as? [String: String], ["kind": "pendant", "deviceId": "pendant-1", "name": "Pendant"])
        XCTAssertEqual(made["startedAt"] as? String, start.ISO8601Format())
        XCTAssertTrue(made["clockUncertaintySeconds"] is NSNull)
        XCTAssertEqual(made["title"] as? String, "Garden planning")
        XCTAssertEqual(made["tags"] as? [String], ["Garden"])
        XCTAssertEqual(Set(made["languages"] as? [String] ?? []), ["en", "hi"])
        XCTAssertEqual(made["mergedFrom"] as? [String], [from.uuidString])
        XCTAssertEqual(made["notes"] as? String, "Mine")
        XCTAssertEqual(made["audio"] as? [String: Bool], ["available": true])

        let transcript = try XCTUnwrap(made["transcript"] as? [String: Any])
        XCTAssertTrue((transcript["hash"] as? String)?.hasPrefix("sha256:") == true)
        XCTAssertTrue(transcript["producer"] is NSNull)
        let lines = try XCTUnwrap(transcript["lines"] as? [[String: Any]])
        XCTAssertEqual(lines.map { $0["text"] as? String }, ["Haan", "Yes", "I will order the hose."], "in time order, without hidden and empty lines")
        let line = lines[2]
        XCTAssertEqual(line["id"] as? String, recording.transcriptSegments[0].id.uuidString)
        XCTAssertEqual(line["start"] as? String, start.addingTimeInterval(101).ISO8601Format())
        XCTAssertEqual(line["end"] as? String, start.addingTimeInterval(104).ISO8601Format())
        XCTAssertEqual(line["audioOffset"] as? Double, 11.2)
        XCTAssertEqual(line["language"] as? String, "en")
        let speakers = lines.map { $0["speaker"] as? [String: Any] }
        XCTAssertNil(speakers[1])
        XCTAssertTrue(lines[1]["speaker"] is NSNull)
        XCTAssertEqual(speakers.map { $0?["attribution"] as? String }, ["guessed", nil, "confirmed"])
        XCTAssertEqual(speakers.map { $0?["name"] as? String }, ["Mira", nil, "Dev"])
        XCTAssertEqual(speakers.map { $0?["isOwner"] as? Bool }, [false, nil, true])
        XCTAssertEqual(speakers[2]?["label"] as? String, "Speaker 1")
        XCTAssertTrue(speakers[2]?["personId"] is NSNull)

        let summary = try XCTUnwrap(made["summary"] as? [String: Any])
        XCTAssertEqual(Set(summary.keys), ["text", "editedByUser", "createdAt", "decisions", "openQuestions", "tasks"])
        XCTAssertEqual(summary["text"] as? String, "S")
        XCTAssertEqual(summary["editedByUser"] as? Bool, false)
        XCTAssertEqual(summary["decisions"] as? [String], ["D"])
        XCTAssertEqual(summary["openQuestions"] as? [String], ["Q"])
        let task = try XCTUnwrap((summary["tasks"] as? [[String: Any]])?.first)
        XCTAssertEqual(task["text"] as? String, "Order")
        XCTAssertEqual(task["owner"] as? String, "Dev")
        XCTAssertEqual(task["done"] as? Bool, true)
    }

    func testAnUnnamedSpeakerHasNoName() throws {
        let made = try json(item(recording { $0.speakerNames = [:]; $0.guessedSpeakerLabels = [] }))
        let line = ((made["transcript"] as? [String: Any])?["lines"] as? [[String: Any]])?.last
        let speaker = try XCTUnwrap(line?["speaker"] as? [String: Any])
        XCTAssertEqual(speaker["attribution"] as? String, "none")
        XCTAssertTrue(speaker["name"] is NSNull)
    }

    /// Silent pages come hours after the last sound, and `endedAt` of the library is the time of the last page.
    func testTheEndIsTheLastSoundOrLine() {
        XCTAssertEqual(item(recording()).endedAt, start.addingTimeInterval(105), "the end of the last line, also of a hidden one")
        XCTAssertEqual(item(recording { $0.transcribedThrough = 30 }).endedAt, start.addingTimeInterval(120), "the audio goes on after the last line")
        XCTAssertEqual(item(recording { $0.transcriptSegments = []; $0.processingState = .captured }).endedAt, start.addingTimeInterval(100))
        let mac = recording { $0.source = .systemAudio; $0.clockAnchors = [] }
        XCTAssertEqual(item(mac).endedAt, start.addingTimeInterval(7_200))
        XCTAssertNil(item(recording { $0.source = .imported; $0.clockAnchors = []; $0.endedAt = nil; $0.transcriptSegments = [] }).endedAt)
    }

    func testSources() {
        func source(_ source: RecordingSource) -> GatewayItem.Source { item(recording { $0.source = source }).source }
        XCTAssertEqual(source(.pendant(deviceName: "")), .init(kind: "pendant", deviceId: "pendant-1", name: "Pendant"))
        XCTAssertEqual(source(.macApplication(name: "Zoom")), .init(kind: "mac", deviceId: "mac-1", name: "Zoom"))
        XCTAssertEqual(source(.systemAudio), .init(kind: "mac", deviceId: "mac-1", name: "System Audio"))
        XCTAssertEqual(source(.imported), .init(kind: "imported", deviceId: nil, name: "Imported"))
    }

    func testAPartOutsideTheScopesIsNotThereAndAnEmptyOneIsNull() throws {
        let made = try json(item(recording()), [.items])
        for part in ["transcript", "summary", "notes", "audio"] { XCTAssertNil(made[part], part) }
        XCTAssertNotNil(made["title"])
        for (scope, part) in [(GatewayScope.transcripts, "transcript"), (.summaries, "summary"), (.notes, "notes"), (.media, "audio")] {
            let one = try json(item(recording()), [.items, scope])
            XCTAssertEqual(Set(["transcript", "summary", "notes", "audio"].filter { one[$0] != nil }), [part])
        }
        let empty = try json(item(recording { $0.notes = "  " }))
        XCTAssertTrue(empty["notes"] is NSNull)
        XCTAssertTrue(empty["summary"] is NSNull)
        let task = try json(item(recording { $0.actionItems = [ActionItem(text: "Alone")] }))["summary"] as? [String: Any]
        XCTAssertTrue(task?["text"] is NSNull, "a task that the owner added, without a summary")
    }

    func testTheTextGoesOutWhenItIsReadyAndTheAudioRests() throws {
        func parts(_ recording: LibraryRecording, at now: Date) throws -> [String] {
            let made = try json(item(recording, now: now))
            return [made["state"] as? String ?? ""] + ["transcript", "summary", "notes"].filter { made[$0] != nil }
        }
        let rests = GatewayItem.settles(recording())
        XCTAssertEqual(rests, start.addingTimeInterval(1_800))
        XCTAssertEqual(try parts(recording(), at: rests), ["ready", "transcript", "summary", "notes"])
        XCTAssertEqual(try parts(recording(), at: rests.addingTimeInterval(-1)), ["processing", "notes"])
        for state in [LibraryProcessingState.captured, .queued, .processing] {
            XCTAssertEqual(try parts(recording { $0.processingState = state }, at: now), ["processing", "notes"])
        }
        XCTAssertEqual(try parts(recording { $0.processingState = .failed }, at: now), ["failed", "notes"])
        XCTAssertEqual(GatewayItem.settles(recording { $0.audioChangedAt = nil; $0.createdAt = self.start.addingTimeInterval(5) }), start.addingTimeInterval(1_805))
    }

    func testTheHashOfTheTextAndTheDigestOfTheItem() {
        let first = recording()
        func same(_ change: (inout LibraryRecording) -> Void) -> (text: Bool, item: Bool) {
            var changed = first
            change(&changed)
            let old = item(first), new = item(changed)
            return (old.textHash == new.textHash, old.digest == new.digest)
        }
        XCTAssertTrue(same { $0.updatedAt = .distantFuture; $0.transcribedThrough = 1; $0.speakerPrints = ["Speaker 1": [1]] } == (true, true), "nothing that a client can see")
        for change in [{ $0.title = "B" }, { $0.notes = "n" }, { $0.decisions = ["d"] }, { $0.tags = [] }, { $0.mediaRelativePath = nil }] as [(inout LibraryRecording) -> Void] {
            XCTAssertTrue(same(change) == (true, false))
        }
        for change in [{ $0.transcriptSegments[0].text = "B" }, { $0.speakerNames["Speaker 1"] = "B" }, { $0.guessedSpeakerLabels = [] },
                       { $0.hiddenSegmentIDs = [] }, { $0.clockAnchors = [] }] as [(inout LibraryRecording) -> Void] {
            XCTAssertTrue(same(change) == (false, false))
        }
        XCTAssertNil(item(recording { $0.processingState = .captured }).textHash)
    }

    func testNoVoicePrintNoHiddenTextAndNoMark() throws {
        let recording = recording { $0.speakerPrints = ["Speaker 1": [0.123_456]]; $0.tags = ["Garden", " private "] }
        let text = String(decoding: try item(recording).json(scopes: all, revision: 1, changedAt: start), as: UTF8.self)
        for word in ["secret", "123456", "rivate", recording.transcriptSegments[4].id.uuidString] { XCTAssertFalse(text.contains(word), word) }
    }
}
