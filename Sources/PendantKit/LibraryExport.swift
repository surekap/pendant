import Domain
import Foundation

/// The text of settled Pendant recordings, as the program that fills SecondBrain reads it (`lesslimitless export`).
/// `make` is a pure function of its inputs: the same library always gives the same JSON.
public struct LibraryExport: Encodable, Equatable, Sendable {
    /// A recording whose audio or text changed less than this many seconds ago is not exported yet: the Pendant may
    /// still be adding to it.
    public static let settleTime: TimeInterval = 1800

    public struct Line: Encodable, Equatable, Sendable {
        public let start: Date
        /// `start` plus the length of the line. Never looked up in the clock anchors.
        public let end: Date
        public let text: String
        /// The name of the voice, trimmed. Nil, written as `null`, when the voice has no name.
        public let speaker: String?
        public let isOwner: Bool

        private enum CodingKeys: String, CodingKey { case start, end, text, speaker, isOwner }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(start, forKey: .start)
            try container.encode(end, forKey: .end)
            try container.encode(text, forKey: .text)
            if let speaker { try container.encode(speaker, forKey: .speaker) } else { try container.encodeNil(forKey: .speaker) }
            try container.encode(isOwner, forKey: .isOwner)
        }
    }

    public struct Recording: Encodable, Equatable, Sendable {
        public let id: UUID
        public let title: String
        public let startedAt: Date
        public let endedAt: Date
        public let lines: [Line]
    }

    public let version = 1
    public let exportedAt: Date
    public let recordings: [Recording]
    public let merged: [MergedRecordings.Entry]

    private enum CodingKeys: String, CodingKey { case version, exportedAt, recordings, merged }

    /// A recording is exported when it is a Pendant recording, it is `ready`, its audio or text has not changed for
    /// `settleTime`, and it has at least one visible line with text. `merged` has the recordings that were merged
    /// away, each with the recording it ended up in, if that one is in this export.
    public static func make(recordings: [LibraryRecording], owner: OwnerProfile, merged: [MergedRecordings.Entry], now: Date) -> LibraryExport {
        let exported = recordings.compactMap { recording -> Recording? in
            guard case .pendant = recording.source, recording.processingState == .ready else { return nil }
            let changed = recording.audioChangedAt ?? recording.createdAt
            guard now.timeIntervalSince(changed) >= settleTime else { return nil } // also false when `changed` is in the future
            let lines = lines(of: recording, owner: owner)
            guard let last = lines.last else { return nil }
            return Recording(id: recording.id, title: recording.title, startedAt: recording.startedAt,
                             endedAt: recording.endedAt ?? last.end, lines: lines)
        }.sorted { ($0.startedAt, $0.id.uuidString) < ($1.startedAt, $1.id.uuidString) }
        return LibraryExport(exportedAt: now, recordings: exported,
                             merged: mergedEntries(merged, library: Set(recordings.map(\.id)), exported: Set(exported.map(\.id))))
    }

    private static func lines(of recording: LibraryRecording, owner: OwnerProfile) -> [Line] {
        let ordered = recording.visibleSegments.enumerated().sorted {
            ($0.element.startTime, $0.offset) < ($1.element.startTime, $1.offset)
        }.map(\.element)
        return ordered.compactMap { segment in
            let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            let start = recording.wallClock(atOffset: segment.startTime)
            let name = segment.speaker.flatMap { recording.speakerNames[$0] }?.trimmingCharacters(in: .whitespacesAndNewlines)
            let speaker = (name?.isEmpty ?? true) ? nil : name
            return Line(start: start, end: start.addingTimeInterval(max(0, segment.endTime - segment.startTime)), text: text,
                        speaker: speaker, isOwner: speaker.map(owner.isOwner) ?? false)
        }
    }

    /// Follows chains (A into B, then B into C gives A into C and B into C) and stops at a loop. An entry whose last
    /// target is not in this export is left out. An entry for a recording that is still in the library is stale.
    private static func mergedEntries(_ entries: [MergedRecordings.Entry], library: Set<UUID>, exported: Set<UUID>) -> [MergedRecordings.Entry] {
        var target: [UUID: UUID] = [:]
        for entry in entries where !library.contains(entry.id) { target[entry.id] = entry.into } // the last entry for an id wins
        var result: [MergedRecordings.Entry] = []
        for (id, first) in target {
            var current = first
            var seen: Set<UUID> = [id]
            var looped = false
            while let next = target[current] {
                if !seen.insert(current).inserted { looped = true; break }
                current = next
            }
            if !looped, !seen.contains(current), exported.contains(current) { result.append(.init(id: id, into: current)) }
        }
        return result.sorted { $0.id.uuidString < $1.id.uuidString }
    }

    /// Reads an existing library folder and builds the export. It changes nothing on disk, so it works while the app
    /// runs. A missing folder is an error and is not created. A folder with no `library.json` gives empty lists.
    /// A damaged `library.json` or `merged-recordings.json` throws: a silent loss would leave copies in the other program.
    public static func read(root: URL, now: Date = Date()) throws -> LibraryExport {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        let recordings: [LibraryRecording]
        do { recordings = try LocalLibraryStore.readOnlyRecordings(in: root) } catch {
            throw LibraryExportError.unreadable("library.json cannot be read, so nothing was exported")
        }
        let merged: [MergedRecordings.Entry]
        do { merged = try MergedRecordings(root: root).entries } catch {
            throw LibraryExportError.unreadable("\(MergedRecordings.fileName) cannot be read, so nothing was exported")
        }
        return make(recordings: recordings, owner: OwnerProfile.load(root: root), merged: merged, now: now)
    }

    /// The JSON text: UTC times without fractions, the same keys in the same order every time.
    public func json() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self) + Data("\n".utf8)
    }
}

public enum LibraryExportError: Error, LocalizedError, Equatable, Sendable {
    case unreadable(String)
    public var errorDescription: String? {
        switch self { case .unreadable(let text): text }
    }
}
