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
    public func add(_ id: UUID, into: UUID) throws {
        let descriptor = open(root.appendingPathComponent("merged-recordings.lock").path, O_CREAT | O_RDWR, 0o600)
        guard descriptor >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX) == 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { flock(descriptor, LOCK_UN) }
        var list = try entries
        list.removeAll { $0.id == id }
        list.append(Entry(id: id, into: into))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(File(entries: list)).write(to: fileURL, options: .atomic)
    }
}
