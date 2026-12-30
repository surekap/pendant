import Domain
import Foundation

/// Read the committed state at the point of export. A job can outlive both the
/// selection that started it and the user's permission to send its contents.
public struct RecordingAccess: Sendable {
    public enum Denied: LocalizedError {
        case recording, provider
        public var errorDescription: String? {
            switch self {
            case .recording: "This recording is private or no longer available for sharing."
            case .provider: "The provider settings changed. Start the operation again."
            }
        }
    }

    private let root: URL
    public init(root: URL) { self.root = root }

    public func shareable() throws -> [LibraryRecording] {
        guard let rows = try LocalLibraryStore.readOnlyLibrary(in: root)?.recordings else { throw Denied.recording }
        let hidden = try hiddenIDs(in: rows)
        return rows.filter { !hidden.contains($0.id) }
    }

    public func hiddenIDs(in rows: [LibraryRecording]) throws -> Set<UUID> {
        var hidden = try MergedRecordings(root: root).privateIDs(of: rows)
        if !pendantHistoryAvailable {
            for row in rows {
                if case .pendant = row.source { hidden.insert(row.id) }
            }
        }
        return hidden
    }

    public var pendantHistoryAvailable: Bool {
        let deleted = DeletedEncounterRegistry(fileURL: root.appendingPathComponent(DeletedEncounterRegistry.fileName))
        let boundaries = ConversationBoundaries(fileURL: root.appendingPathComponent("conversation-boundaries.json"))
        return deleted.damagedFile == nil && boundaries.damagedFile == nil
    }

    public func require(_ selected: [LibraryRecording]) throws {
        guard !selected.isEmpty, !selected.contains(where: \.isPrivate),
            let rows = try? shareable()
        else { throw Denied.recording }
        let byID = Dictionary(grouping: rows, by: \.id)
        for row in selected {
            guard let matches = byID[row.id], matches.count == 1,
                matches[0].mediaRelativePath == row.mediaRelativePath
            else { throw Denied.recording }
        }
    }
}
