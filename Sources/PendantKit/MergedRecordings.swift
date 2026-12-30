import Domain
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
        /// When the entry was written. It says that the text of `id`, as it was then, is in `into`. If `id` is in the
        /// library again and its audio changed after this time, the entry is out of date. Dates are kept as seconds
        /// with all digits, so the comparison with `audioChangedAt` is exact.
        public let at: Date
        public init(id: UUID, into: UUID, at: Date) { self.id = id; self.into = into; self.at = at }
    }

    private struct File: Codable { var entries: [Entry] }

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }

    public let root: URL
    public init(root: URL) { self.root = root }

    private var fileURL: URL { root.appendingPathComponent(Self.fileName, isDirectory: false) }

    /// In the order they were added. A missing file is an empty list; a file that exists and cannot be read throws.
    public var entries: [Entry] {
        get throws {
            guard FileManager.default.fileExists(atPath: fileURL.path) else { return [] }
            return try Self.decoder.decode(File.self, from: Data(contentsOf: fileURL)).entries
        }
    }

    /// Notes that `id` was merged into `into`. An older entry for the same `id` is replaced. The library folder must
    /// exist. Two processes that add at the same time wait for each other.
    public func add(_ id: UUID, into: UUID, at: Date = Date()) throws { try addAll([id], into: into, at: at) }

    /// The recordings of `leftovers` that still need a note that their audio, and so their text, is now in `target`.
    /// One whose note is already there, and not out of date, needs none.
    public static func unnoted(_ leftovers: [LibraryRecording], into target: UUID, entries: [Entry]) -> [UUID] {
        leftovers.filter { recording in !entries.contains { $0.into == target && isCurrent($0, for: recording) } }.map(\.id)
    }

    /// Why these recordings, given in time order, may not be merged yet, or nil if they may.
    public static func transcriptProblem(_ recordings: [LibraryRecording]) -> String? {
        // The joined transcript is kept up to the first audio without one, and what comes after it is transcribed again.
        guard let first = recordings.firstIndex(where: { $0.processingState != .ready }) else { return nil }
        let loses = recordings[(first + 1)...].contains { $0.processingState == .ready || !$0.transcriptSegments.isEmpty }
        return loses ? "Transcribe all selected recordings first, so that no corrections are lost." : nil
    }

    /// The recording that has the audio of a merged one now.
    static func holder(of id: UUID, in recordings: [LibraryRecording], entries: [Entry]) -> LibraryRecording? {
        var id = id, seen: Set<UUID> = []
        while seen.insert(id).inserted, let next = entries.last(where: { $0.id == id })?.into {
            if let found = recordings.first(where: { $0.id == next }) { return found }
            id = next
        }
        return nil
    }

    /// The recordings that must not go out: those that are Private, and rows whose audio is now in a private one, because they
    /// still have the old text. Throws when the merges cannot be read and it matters.
    public func privateIDs(of recordings: [LibraryRecording]) throws -> Set<UUID> {
        let marked = Set(recordings.filter(\.isPrivate).map(\.id))
        guard !marked.isEmpty else { return [] }
        return Self.privateIDs(marked: marked, ends: LibraryExport.mergeEnds(recordings: recordings, merged: try entries))
    }

    /// A merge can be interrupted between marking a source and marking its holder.
    static func privateIDs(marked: Set<UUID>, ends: [UUID: UUID]) -> Set<UUID> {
        let holders = marked.union(marked.compactMap { ends[$0] })
        return holders.union(ends.filter { holders.contains($0.value) }.keys)
    }

    /// True while an entry says that `recording` is merged away.
    public static func isMergedAway(_ recording: LibraryRecording, entries: [Entry]) -> Bool {
        entries.contains { isCurrent($0, for: recording) }
    }

    private static func isCurrent(_ entry: Entry, for recording: LibraryRecording) -> Bool {
        entry.id == recording.id && !(recording.audioChangedAt.map { $0 > entry.at } ?? false)
    }

    /// Notes several merges in one atomic write: all of them or none.
    public func addAll(_ ids: [UUID], into: UUID, at: Date = Date()) throws {
        let descriptor = try openLock()
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX) == 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { flock(descriptor, LOCK_UN) }
        var list = try entries
        list.removeAll { ids.contains($0.id) }
        list += ids.map { Entry(id: $0, into: into, at: at) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .secondsSince1970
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
    public func finishMerge(_ others: [UUID], into first: UUID, store: LocalLibraryStore, at: Date = Date()) async throws -> [UUID] {
        try addAll(others, into: first, at: at)
        var failed: [UUID] = []
        for id in others {
            do { try await store.delete(id: id, mergedInto: first) } catch { failed.append(id) }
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
