import Domain
import XCTest

@testable import PendantKit

/// A second writer finishes while the provider owns the request.
private struct DelayedProvider: SummaryBackend {
    let whileWaiting: @Sendable () async throws -> Void

    func complete(system: String, transcript: String) async throws -> SummaryCompletion {
        try await whileWaiting()
        return SummaryCompletion(text: #"{"summary":"Late result"}"#, disposition: "test")
    }
}

final class BackgroundResultTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    func testDelayedSummaryKeepsNewNotesAndInPlaceCorrections() async throws {
        let app = try LocalLibraryStore(rootURL: root)
        let editor = try LocalLibraryStore(rootURL: root)
        for changeNotes in [true, false] {
            let original = LibraryRecording(
                title: "Meeting", source: .imported, notes: "Old",
                generatedArtifacts: [.init(kind: "summary", text: "First")])
            try await app.create(original)
            let provider = DelayedProvider {
                try await editor.update(id: original.id) {
                    if changeNotes { $0.notes = "New" } else { $0.generatedArtifacts[0].text = "Corrected" }
                }
            }
            let answer = try await provider.complete(system: "", transcript: "Original")
            let edited = try LocalLibraryStore.readOnlyRecordings(in: root).first { $0.id == original.id }
            do {
                try await app.applyGenerated(.summary, basedOn: original) { $0.generatedArtifacts[0].text = answer.text }
                XCTFail("The old result must be discarded")
            } catch is LocalLibraryStore.StaleResult {}
            let latest = await app.recording(id: original.id)
            XCTAssertEqual(latest, edited)
        }
    }

    func testOnlyRelevantEditsBlockGeneratedResults() async throws {
        let store = try LocalLibraryStore(rootURL: root)
        let row = LibraryRecording(title: "Work", source: .imported)
        try await store.create(row)
        try await store.update(id: row.id) { $0.tags = ["Review"] }
        let saved = try await store.applyGenerated(.summary, basedOn: row) { $0.decisions = ["New"] }
        XCTAssertEqual(saved.tags, ["Review"])
        XCTAssertEqual(saved.decisions, ["New"])
        try await store.update(id: row.id) { $0.transcriptSegments = [.init(startTime: 0, endTime: 1, text: "Changed")] }
        for work in [LocalLibraryStore.GeneratedWork.summary, .cleanText, .translation] {
            do {
                try await store.applyGenerated(work, basedOn: saved) { _ in XCTFail("Should never run") }
                XCTFail("Changed transcript")
            } catch is LocalLibraryStore.StaleResult {}
        }
    }

    func testRecapIsInvalidatedByActualInputsAndLegacyCachesAreIgnored() async throws {
        var row = LibraryRecording(title: "Lunch", source: .imported, generatedArtifacts: [.init(kind: "summary", text: "Original")])
        row.actionItems = [ActionItem(text: "Book")]
        let result = try await DayRecap.write([row], backend: DelayedProvider {})
        let recap = try XCTUnwrap(result)
        XCTAssertTrue(recap.isCurrent(in: [row]))
        let changes: [(inout LibraryRecording) -> Void] = [
            { $0.generatedArtifacts[0].text = "Corrected" }, { $0.actionItems[0].state = .completed },
            { $0.actionItems[0].owner = "Owner" }, { $0.decisions = ["Go"] }, { $0.openQuestions = ["When?"] },
            { $0.title = "Different" }, { $0.setPrivate(true) },
        ]
        for change in changes {
            var latest = row
            change(&latest)
            XCTAssertFalse(recap.isCurrent(in: [latest]))
            try recap.save(for: row.startedAt, in: root)
            DayRecap.prune(in: root, keeping: [latest])
            XCTAssertNil(DayRecap.load(for: row.startedAt, in: root))
        }
        let legacy = Data(#"{"text":"old","disposition":"test","sources":["\#(recap.sources[0])"]}"#.utf8)
        XCTAssertFalse(try JSONDecoder().decode(DayRecap.self, from: legacy).isCurrent(in: [row]))
    }

    func testBatchRecoveryRechecksStateAndSkipsMissingAndUnrelatedRows() async throws {
        let store = try LocalLibraryStore(rootURL: root)
        let other = try LocalLibraryStore(rootURL: root)
        for failed in [false, true] {
            let rows = (0..<5).map { index in
                LibraryRecording(
                    title: "\(index)", source: .imported, mediaRelativePath: "\(index).wav",
                    processingState: failed ? .failed : .processing)
            }
            for row in rows { try await store.create(row) }
            try await other.delete(id: rows[2].id)
            try await other.update(id: rows[3].id) { $0.processingState = .ready }
            try await other.update(id: rows[4].id) {
                if failed { $0.mediaRelativePath = nil } else { $0.processingState = .failed }
            }
            let beforeBatch = try LocalLibraryStore.readOnlyRecordings(in: root)
            let ids = rows.map(\.id) + [rows[0].id]
            let reason: LocalLibraryStore.Requeue = failed ? .failed : .interrupted
            let count = try await store.requeue(reason, candidates: ids)
            XCTAssertEqual(count, 2)
            let first = await store.recording(id: rows[0].id)
            let second = await store.recording(id: rows[1].id)
            XCTAssertEqual(first?.processingState, .captured)
            XCTAssertEqual(first?.updatedAt, second?.updatedAt)
            let persisted = try LocalLibraryStore.readOnlyRecordings(in: root)
            for untouched in beforeBatch where !ids.prefix(2).contains(untouched.id) {
                XCTAssertTrue(persisted.contains(untouched))
            }
            let file = root.appendingPathComponent("library.json")
            let before = try FileManager.default.attributesOfItem(atPath: file.path)[.systemFileNumber] as? NSNumber
            let again = try await store.requeue(reason, candidates: ids)
            XCTAssertEqual(again, 0)
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.systemFileNumber] as? NSNumber, before)
        }
    }
}
