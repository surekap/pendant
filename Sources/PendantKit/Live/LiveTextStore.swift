import Domain
import Foundation

public struct LiveSession: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let start: Date
    /// Nil while it goes on, or when the app ended in the middle of it.
    public var end: Date?
    public var lines: [LiveLine]

    public init(id: UUID, start: Date, end: Date? = nil, lines: [LiveLine] = []) {
        (self.id, self.start, self.end, self.lines) = (id, start, end, lines)
    }

    /// The last sign of it.
    var last: Date { max(end ?? start, lines.map(\.end).max() ?? start) }
}

/// The live text on the disk: one file for each session in `Live`, apart from `library.json`. So nothing that reads the
/// library, such as the export, the MCP or the iPhone, can take it for a transcript.
public struct LiveTextStore: Sendable {
    /// The times of pages and of live lines can differ a little.
    private static let slack: TimeInterval = 5
    private let folder: URL

    public init(libraryFolder: URL) { folder = libraryFolder.appendingPathComponent("Live", isDirectory: true) }

    private func file(_ id: UUID) -> URL { folder.appendingPathComponent("\(id.uuidString).json") }
    private func files() -> [URL] { (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] }

    public func save(_ session: LiveSession) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try PhoneLink.encoder.encode(session).write(to: file(session.id), options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file(session.id).path)
    }

    /// The oldest first. A file that cannot be read gets another name, so that it does no harm.
    public func sessions() -> [LiveSession] {
        files().filter { $0.pathExtension == "json" }.compactMap { file in
            guard let data = try? Data(contentsOf: file) else { return nil }
            if let session = try? PhoneLink.decoder.decode(LiveSession.self, from: data) { return session }
            try? FileManager.default.moveItem(at: file, to: file.appendingPathExtension("damaged"))
            return nil
        }.sorted { $0.start < $1.start }
    }

    public func delete(_ id: UUID) throws {
        do { try FileManager.default.removeItem(at: file(id)) } catch let error as CocoaError where error.code == .fileNoSuchFile {}
    }

    /// Deletes what the final transcripts replaced, and all that is a week old. The answer has the recordings that replaced
    /// a session.
    public func clean(recordings: [LibraryRecording], now: Date) throws -> [UUID: [UUID]] {
        for file in files() where file.pathExtension == "damaged" {
            let changed = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            if let changed, now.timeIntervalSince(changed) >= LiveLimits.textKept { try FileManager.default.removeItem(at: file) }
        }
        let finished = recordings.filter { $0.processingState == .ready && !$0.transcriptSegments.isEmpty }
        var replaced: [UUID: [UUID]] = [:]
        for session in sessions() {
            if now.timeIntervalSince(session.last) >= LiveLimits.textKept {
                try delete(session.id)
            } else if session.end != nil {
                let covering = session.lines.filter { !$0.isGap }.map { line in finished.first { Self.covers($0, line) }?.id }
                guard !covering.contains(nil) else { continue }
                try delete(session.id)
                var ids: [UUID] = []
                for id in covering.compactMap({ $0 }) where !ids.contains(id) { ids.append(id) }
                if !ids.isEmpty { replaced[session.id] = ids }
            }
        }
        return replaced
    }

    /// A deleted recording leaves no live text of its time.
    public func deleteLines(of recordings: [LibraryRecording]) throws {
        for var session in sessions() {
            let left = session.lines.filter { line in !recordings.contains { Self.touches($0, line) } }
            guard left != session.lines else { continue }
            session.lines = left
            if left.contains(where: { !$0.isGap }) || session.end == nil { try save(session) } else { try delete(session.id) }
        }
    }

    private static func end(_ recording: LibraryRecording) -> Date { recording.startedAt.addingTimeInterval(recording.duration ?? 0) }
    /// Glasses and files can have the same time as the Pendant, but not its sound.
    private static func isOtherDevice(_ recording: LibraryRecording) -> Bool { if case .imported = recording.source { true } else { false } }
    private static func covers(_ recording: LibraryRecording, _ line: LiveLine) -> Bool {
        !isOtherDevice(recording) && line.start >= recording.startedAt.addingTimeInterval(-slack) && line.end <= end(recording).addingTimeInterval(slack)
    }
    static func touches(_ recording: LibraryRecording, _ line: LiveLine) -> Bool {
        !isOtherDevice(recording) && line.start < end(recording).addingTimeInterval(slack) && line.end > recording.startedAt.addingTimeInterval(-slack)
    }
}
