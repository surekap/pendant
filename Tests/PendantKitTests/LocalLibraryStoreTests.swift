import Foundation
import XCTest
@testable import PendantKit
import Domain

final class LocalLibraryStoreTests: XCTestCase {
    func testPersistsAndReloadsRecording() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
        let recording = LibraryRecording(title: "Planning", source: .imported, mediaRelativePath: "media/plan.wav", startedAt: timestamp, createdAt: timestamp, updatedAt: timestamp, notes: "Keep this")
        let store = try LocalLibraryStore(rootURL: root)
        try await store.create(recording)

        let reloaded = try LocalLibraryStore(rootURL: root)
        let restored = await reloaded.recording(id: recording.id)
        XCTAssertEqual(restored, recording)
    }

    func testTwoStoresOnOneDirectoryKeepEachOthersWrites() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try LocalLibraryStore(rootURL: root)
        let cli = try LocalLibraryStore(rootURL: root)
        let first = LibraryRecording(title: "From the app", source: .imported)
        let second = LibraryRecording(title: "From the CLI", source: .imported)

        try await app.upsert(first)
        try await cli.upsert(second)
        var edited = second
        edited.tags = ["edited"]
        try await cli.upsert(edited)

        let appView = await app.recordings()
        XCTAssertEqual(Set(appView.map(\.id)), [first.id, second.id])
        let seen = await app.recording(id: second.id)
        XCTAssertEqual(seen?.tags, ["edited"])
        let cliView = await cli.recordings()
        XCTAssertEqual(Set(cliView.map(\.id)), [first.id, second.id])
    }

    func testUpdateOnlyChangesTouchedFieldsOfTheLatestCopy() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try LocalLibraryStore(rootURL: root)
        let cli = try LocalLibraryStore(rootURL: root)
        let recording = LibraryRecording(title: "Call", source: .imported)
        try await app.create(recording)

        // The app starts a long job holding `recording`; meanwhile the CLI edits tags.
        try await cli.update(id: recording.id) { $0.tags = ["from-cli"] }
        try await app.update(id: recording.id) { $0.processingState = .ready }

        let latest = await cli.recording(id: recording.id)
        let merged = try XCTUnwrap(latest)
        XCTAssertEqual(merged.tags, ["from-cli"])
        XCTAssertEqual(merged.processingState, .ready)

        do {
            try await app.update(id: UUID()) { _ in }
            XCTFail("expected recordingNotFound")
        } catch {
            XCTAssertTrue(error is LocalLibraryStoreError)
        }
    }

    func testUnicodeSearchAndRankingIncludesMatchFields() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LocalLibraryStore(rootURL: root)
        let title = LibraryRecording(title: "Café review", source: .imported)
        let transcript = LibraryRecording(
            title: "Other", source: .imported,
            transcriptSegments: [TranscriptSegment(startTime: 0, endTime: 1, text: "The cafe review is complete")]
        )
        try await store.upsert(transcript)
        try await store.upsert(title)

        let results = await store.search("CAFE review")
        XCTAssertEqual(results.map(\.recording.id), [title.id, transcript.id])
        XCTAssertEqual(results.first?.matchedFields, [.title])
        XCTAssertTrue(results[1].matchedFields.contains(.transcript))
    }

    func testDeleteRemovesOwnedMediaAndRejectsTraversal() async throws {
        let root = try makeRoot()
        let outside = root.deletingLastPathComponent().appendingPathComponent("outside-\(UUID().uuidString).wav")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: outside)
        }
        let media = root.appendingPathComponent("media/audio.wav")
        try FileManager.default.createDirectory(at: media.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1]).write(to: media)
        try Data([2]).write(to: outside)
        let store = try LocalLibraryStore(rootURL: root)
        let recording = LibraryRecording(title: "Owned", source: .imported, mediaRelativePath: "media/audio.wav")
        try await store.upsert(recording)
        try await store.delete(id: recording.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: media.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.path))

        let unsafe = LibraryRecording(title: "Unsafe", source: .imported, mediaRelativePath: "../\(outside.lastPathComponent)")
        await XCTAssertThrowsErrorAsync(try await store.upsert(unsafe)) { error in
            XCTAssertEqual(error as? LocalLibraryStoreError, .invalidMediaRelativePath("../\(outside.lastPathComponent)"))
        }
    }

    func testRemoveMediaKeepsTheTextAndRemovesTheWholeExportFolder() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let exportDir = root.appendingPathComponent("PendantAudio/pendant-abc.wav.export")
        try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)
        try Data([1]).write(to: exportDir.appendingPathComponent("audio.wav"))
        try Data([2]).write(to: exportDir.appendingPathComponent("manifest.json"))
        let store = try LocalLibraryStore(rootURL: root)
        let recording = LibraryRecording(
            title: "Keep my words", source: .pendant(deviceName: "Pendant"),
            mediaRelativePath: "PendantAudio/pendant-abc.wav.export/audio.wav",
            notes: "notes stay",
            transcriptSegments: [TranscriptSegment(startTime: 0, endTime: 1, text: "hello")]
        )
        try await store.upsert(recording)

        try await store.removeMedia(id: recording.id, pendantEncounterKey: "encounter-1")

        let storedKept = await store.recording(id: recording.id)
        let kept = try XCTUnwrap(storedKept)
        XCTAssertNil(kept.mediaRelativePath)
        XCTAssertEqual(kept.pendantEncounterKey, "encounter-1")
        XCTAssertEqual(kept.notes, "notes stay")
        XCTAssertEqual(kept.transcriptSegments.map(\.text), ["hello"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: exportDir.path), "a manifest without audio would break the next sync")
        // Reloading proves it was persisted, not just held in memory.
        let reloaded = try LocalLibraryStore(rootURL: root)
        let reloadedRecording = await reloaded.recording(id: recording.id)
        XCTAssertNil(reloadedRecording?.mediaRelativePath)
    }

    func testUnwritableMediaDirectoryPreservesTheReference() async throws {
        let root = try makeRoot(), fm = FileManager.default
        let folder = root.appendingPathComponent("media")
        let file = folder.appendingPathComponent("a.wav")
        defer {
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
            try? fm.removeItem(at: root)
        }
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data([1]).write(to: file)
        let store = try LocalLibraryStore(rootURL: root)
        let row = LibraryRecording(title: "Keep", source: .imported, mediaRelativePath: "media/a.wav")
        try await store.create(row)
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        do { try await store.removeMedia(id: row.id); XCTFail("Must report failure") } catch {}
        XCTAssertEqual(try LocalLibraryStore.readOnlyRecordings(in: root).first?.mediaRelativePath, row.mediaRelativePath)
        XCTAssertEqual(try Data(contentsOf: file), Data([1]))
    }

    func testAPlainMediaReferenceCannotStageAnEntireLibraryFolder() async throws {
        let root = try makeRoot(), fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let store = try LocalLibraryStore(rootURL: root)
        let folder = root.appendingPathComponent("media")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let audio = folder.appendingPathComponent("other.wav")
        try Data([1]).write(to: audio)
        let row = LibraryRecording(title: "Invalid", source: .imported, mediaRelativePath: "media")
        try await store.create(row)
        await XCTAssertThrowsErrorAsync(try await store.delete(id: row.id)) { error in
            XCTAssertEqual(error as? LocalLibraryStoreError, .invalidMediaRelativePath("media"))
        }
        XCTAssertEqual(try Data(contentsOf: audio), Data([1]))
        XCTAssertFalse(fm.fileExists(atPath: MediaDeletion.journal(root).path))
    }

    func testPendingCleanupIsRetriedWhenTheStagingFolderIsAvailableAgain() async throws {
        let root = try makeRoot().resolvingSymlinksInPath(), fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let store = try LocalLibraryStore(rootURL: root)
        let path = "recording.wav"
        try Data([1]).write(to: root.appendingPathComponent(path))
        let row = LibraryRecording(title: "Partial", source: .systemAudio, mediaRelativePath: path)
        try await store.create(row)
        let entry = try XCTUnwrap(MediaDeletion.stage(root, id: row.id, path: path))
        try await store.update(id: row.id) { $0.mediaRelativePath = nil }
        // Simulate an inaccessible staging directory after commit, independently of filesystem ACLs.
        let trash = root.appendingPathComponent(".trash"), saved = root.appendingPathComponent("saved")
        try fm.moveItem(at: trash, to: saved)
        try Data().write(to: trash)
        let reopening = try LocalLibraryStore(rootURL: root)
        let pending = await reopening.cleanupPending
        XCTAssertTrue(pending)
        XCTAssertTrue(fm.fileExists(atPath: MediaDeletion.journal(root).path))
        try fm.removeItem(at: trash)
        try fm.moveItem(at: saved, to: trash)
        let recovered = try LocalLibraryStore(rootURL: root)
        let clean = await recovered.cleanupPending
        XCTAssertFalse(clean)
        XCTAssertFalse(fm.fileExists(atPath: trash.appendingPathComponent(entry.token.uuidString).path))
        XCTAssertFalse(fm.fileExists(atPath: MediaDeletion.journal(root).path))
    }

    func testReopensOnEitherSideOfTheDeletionCommit() async throws {
        let root = try makeRoot().resolvingSymlinksInPath(), fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let store = try LocalLibraryStore(rootURL: root)
        let path = "MacCapture/A/recording.m4a"
        let folder = root.appendingPathComponent("MacCapture/A")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let raw = folder.appendingPathComponent("raw.caf")
        try Data([1]).write(to: raw)
        let row = LibraryRecording(title: "Crash", source: .systemAudio, mediaRelativePath: path)
        try await store.create(row)
        _ = try XCTUnwrap(MediaDeletion.stage(root, id: row.id, path: path))
        XCTAssertFalse(fm.fileExists(atPath: folder.path))
        _ = try LocalLibraryStore(rootURL: root)
        XCTAssertEqual(try Data(contentsOf: raw), Data([1]))
        let staged = try XCTUnwrap(MediaDeletion.stage(root, id: row.id, path: path))
        try await store.update(id: row.id) { $0.mediaRelativePath = nil }
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data([2]).write(to: raw)
        _ = try LocalLibraryStore(rootURL: root)
        XCTAssertEqual(try Data(contentsOf: raw), Data([2]))
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent(".trash/" + staged.token.uuidString).path))
        XCTAssertFalse(fm.fileExists(atPath: MediaDeletion.journal(root).path))
    }

    func testDeleteAlsoRemovesThePendantExportFolder() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let exportDir = root.appendingPathComponent("PendantAudio/pendant-xyz.wav.export")
        try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)
        try Data([1]).write(to: exportDir.appendingPathComponent("audio.wav"))
        try Data([2]).write(to: exportDir.appendingPathComponent("manifest.json"))
        let store = try LocalLibraryStore(rootURL: root)
        let recording = LibraryRecording(title: "Gone", source: .pendant(deviceName: "Pendant"), mediaRelativePath: "PendantAudio/pendant-xyz.wav.export/audio.wav")
        try await store.upsert(recording)
        try await store.delete(id: recording.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: exportDir.path))
    }

    func testDeletingAMacCaptureRemovesItsFolderWithTheRawSegmentsButNotItsNeighbours() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        func capture(_ name: String) throws -> URL {
            let folder = root.appendingPathComponent("MacCapture/\(name)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for file in ["recording.m4a", "screen-1.caf", "manifest.json"] { try Data([1]).write(to: folder.appendingPathComponent(file)) }
            return folder
        }
        let doomed = try capture("aaa"), neighbour = try capture("bbb")
        let store = try LocalLibraryStore(rootURL: root)
        let recording = LibraryRecording(title: "Capture", source: .systemAudio, mediaRelativePath: "MacCapture/aaa/recording.m4a")
        try await store.upsert(recording)
        try await store.delete(id: recording.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: doomed.path), "the raw segments would keep the deleted sound on disk")
        XCTAssertTrue(FileManager.default.fileExists(atPath: neighbour.appendingPathComponent("screen-1.caf").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("MacCapture").path))
    }

    /// `actionItems` and `language` postdate recordings already saved to disk.
    /// This writes a v1 `library.json` with neither key at all — the shape
    /// every pre-existing install has on disk — and asserts it still loads
    /// instead of throwing `.corruptStore` and wiping the library out from
    /// under the user.
    func testLoadsLegacyLibraryWithoutActionItemsOrLanguageKey() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID().uuidString
        let json = """
        {"version":1,"recordings":[{"id":"\(id)","title":"Legacy","source":{"imported":{}},"startedAt":0,"createdAt":0,"updatedAt":0,"processingState":"captured","notes":"","tags":[],"transcriptSegments":[],"generatedArtifacts":[]}]}
        """
        try Data(json.utf8).write(to: root.appendingPathComponent("library.json"))

        let store = try LocalLibraryStore(rootURL: root)
        let restored = await store.recording(id: UUID(uuidString: id)!)
        XCTAssertEqual(restored?.title, "Legacy")
        XCTAssertEqual(restored?.actionItems, [])
        XCTAssertNil(restored?.language)
    }

    func testSeveralRecordingsChangeTogetherOrNotAtAll() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LocalLibraryStore(rootURL: root)
        let a = LibraryRecording(title: "a", source: .imported, notes: "note"), b = LibraryRecording(title: "b", source: .imported)
        for recording in [a, b] { try await store.create(recording) }
        func saved() async throws -> [String] {
            let fresh = try LocalLibraryStore(rootURL: root)
            return await [store.recording(id: a.id), store.recording(id: b.id), fresh.recording(id: a.id), fresh.recording(id: b.id)].map { $0?.notes ?? "gone" }
        }
        func move(_ all: inout [LibraryRecording]) { (all[0].notes, all[1].notes) = (all[1].notes, all[0].notes) }

        // The second one cannot be saved.
        await XCTAssertThrowsErrorAsync(try await store.update(ids: [a.id, b.id]) { move(&$0); $0[1].mediaRelativePath = "../x" })
        var now = try await saved()
        XCTAssertEqual(now, ["note", "", "note", ""])
        await XCTAssertThrowsErrorAsync(try await store.update(ids: [a.id, UUID()]) { $0[0].notes = "x" })
        now = try await saved()
        XCTAssertEqual(now, ["note", "", "note", ""])
        await XCTAssertThrowsErrorAsync(try await store.update(ids: [a.id, b.id]) { move(&$0); throw CutTextError.linesChanged })
        now = try await saved()
        XCTAssertEqual(now, ["note", "", "note", ""])
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: root.path)
        await XCTAssertThrowsErrorAsync(try await store.update(ids: [a.id, b.id], move))
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        now = try await saved()
        XCTAssertEqual(now, ["note", "", "note", ""])

        try await store.update(ids: [a.id, b.id], move)
        now = try await saved()
        XCTAssertEqual(now, ["", "note", "", "note"])
        let changed = await store.recording(id: b.id)
        XCTAssertGreaterThan(try XCTUnwrap(changed).updatedAt, b.updatedAt)
    }

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LocalLibraryStoreTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
}

private func XCTAssertThrowsErrorAsync<T>(_ expression: @autoclosure () async throws -> T, _ handler: (Error) -> Void = { _ in }, file: StaticString = #filePath, line: UInt = #line) async {
    do {
        _ = try await expression()
        XCTFail("Expected an error", file: file, line: line)
    } catch {
        handler(error)
    }
}
