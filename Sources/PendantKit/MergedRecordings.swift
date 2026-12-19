import Foundation

/// Which recording was merged into which. It is kept in `merged-recordings.json`, next to `library.json`. When the app
/// joins two recordings, the second one is deleted from the library. The text export tells the other program about
/// the join, so that it can remove the copy of the deleted recording.
///
/// The file is written in one step. A file that cannot be read is never replaced: `add` throws instead, because a new
/// file would lose the old entries, and a lost entry leaves a copy in the other program for good.
public struct MergedRecordings: Sendable {
    public static let fileName = "merged-recordings.json"

    public struct Entry: Codable, Equatable, Hashable, Sendable {
        /// The recording that was merged away and no longer exists.
        public let id: UUID
        /// The recording that took its place.
        public let into: UUID
        public init(id: UUID, into: UUID) { self.id = id; self.into = into }
    }

    private struct File: Codable { var entries: [Entry] }

    public let root: URL
    public init(root: URL) { self.root = root }

    private var fileURL: URL { root.appendingPathComponent(Self.fileName, isDirectory: false) }

    /// In the order they were added. A missing file is an empty list; a file that exists and cannot be read throws.
    public var entries: [Entry] {
        get throws {
            guard FileManager.default.fileExists(atPath: fileURL.path) else { return [] }
            return try JSONDecoder().decode(File.self, from: Data(contentsOf: fileURL)).entries
        }
    }

    /// Notes that `id` was merged into `into`. An older entry for the same `id` is replaced. The library folder must
    /// exist. Two processes that add at the same time wait for each other.
    public func add(_ id: UUID, into: UUID) throws { try addAll([id], into: into) }

    /// Notes several merges in one atomic write: all of them or none.
    public func addAll(_ ids: [UUID], into: UUID) throws {
        let descriptor = try openLock()
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX) == 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { flock(descriptor, LOCK_UN) }
        var list = try entries
        list.removeAll { ids.contains($0.id) }
        list += ids.map { Entry(id: $0, into: into) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(File(entries: list)).write(to: fileURL, options: .atomic)
    }

    private func openLock() throws -> Int32 {
        let descriptor = open(root.appendingPathComponent("merged-recordings.lock").path, O_CREAT | O_RDWR, 0o600)
        guard descriptor >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        return descriptor
    }

    /// Run before a merge changes anything: the file can be read and the lock file can be opened for writing.
    /// Throws with the cause in the text. Changes no entry.
    public func preflight() throws {
        do { _ = try entries } catch { throw MergedRecordingsError.unusable("\(Self.fileName) cannot be read, so nothing was merged.") }
        do { close(try openLock()) } catch {
            throw MergedRecordingsError.unusable("The library folder cannot be written to, so nothing was merged.")
        }
    }

    /// The end of a merge, after the joined text is saved in `first`: notes every merged recording in one write, and
    /// only then deletes them one by one. Throws, and deletes nothing, when the entries cannot be written. A delete
    /// that fails does not stop the others; the ids it failed for are returned. Their entries keep their text out of
    /// the export, because it is already in `first`.
    public func finishMerge(_ others: [UUID], into first: UUID, store: LocalLibraryStore) async throws -> [UUID] {
        try addAll(others, into: first)
        var failed: [UUID] = []
        for id in others {
            do { try await store.delete(id: id) } catch { failed.append(id) }
        }
        return failed
    }
}

public enum MergedRecordingsError: Error, LocalizedError, Equatable, Sendable {
    case unusable(String)
    public var errorDescription: String? {
        switch self { case .unusable(let text): text }
    }
}
