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
        /// The name was guessed from the voice, and nobody has confirmed it.
        public let speakerGuessed: Bool
        /// True also for a guessed name.
        public let isOwner: Bool

        private enum CodingKeys: String, CodingKey { case start, end, text, speaker, speakerGuessed, isOwner }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(start, forKey: .start)
            try container.encode(end, forKey: .end)
            try container.encode(text, forKey: .text)
            if let speaker { try container.encode(speaker, forKey: .speaker) } else { try container.encodeNil(forKey: .speaker) }
            try container.encode(speakerGuessed, forKey: .speakerGuessed)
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

    /// One merge, as the other program reads it: only `id` and `into`.
    public struct Merge: Encodable, Equatable, Sendable {
        public let id: UUID
        public let into: UUID
        public init(id: UUID, into: UUID) { self.id = id; self.into = into }
    }

    public let version = 1
    public let exportedAt: Date
    public let recordings: [Recording]
    public let merged: [Merge]

    private enum CodingKeys: String, CodingKey { case version, exportedAt, recordings, merged }

    /// A recording is exported when it is a Pendant recording, it is `ready`, its audio or text has not changed for
    /// `settleTime`, and it has at least one visible line with text. A recording that was merged into another one
    /// (it has an entry whose chain ends at a recording in the library) is never exported, also while that one is
    /// not exported yet, and so is one with the Private mark. `merged` has those entries, and those of recordings already deleted, whose chain ends in
    /// this export.
    public static func make(recordings: [LibraryRecording], owner: OwnerProfile, merged: [MergedRecordings.Entry], now: Date) -> LibraryExport {
        let library = Set(recordings.map(\.id)), ends = mergeEnds(recordings: recordings, merged: merged)
        let hidden = MergedRecordings.privateIDs(marked: Set(recordings.filter(\.isPrivate).map(\.id)), ends: ends)
        let mergedAway = Set(ends.filter { library.contains($0.key) && library.contains($0.value) }.keys)
        let exported = recordings.filter { !mergedAway.contains($0.id) }.compactMap { recording -> Recording? in
            guard case .pendant = recording.source, recording.processingState == .ready, !hidden.contains(recording.id) else { return nil }
            let changed = recording.audioChangedAt ?? recording.createdAt
            guard now.timeIntervalSince(changed) >= settleTime else { return nil } // also false when `changed` is in the future
            let lines = lines(of: recording, owner: owner)
            guard let last = lines.last else { return nil }
            return Recording(id: recording.id, title: recording.title, startedAt: recording.startedAt,
                             endedAt: recording.endedAt ?? last.end, lines: lines)
        }.sorted { ($0.startedAt, $0.id.uuidString) < ($1.startedAt, $1.id.uuidString) }
        let exportedIDs = Set(exported.map(\.id))
        let entries = ends.filter { exportedIDs.contains($0.value) }.map { Merge(id: $0.key, into: $0.value) }
            .sorted { $0.id.uuidString < $1.id.uuidString }
        return LibraryExport(exportedAt: now, recordings: exported, merged: entries)
    }

    /// Where the content of each merged recording is now: the end of its chain. Also of recordings that are deleted already.
    static func mergeEnds(recordings: [LibraryRecording], merged: [MergedRecordings.Entry]) -> [UUID: UUID] {
        let library = Set(recordings.map(\.id))
        var target: [UUID: UUID] = [:]
        let changedAt = Dictionary(recordings.map { ($0.id, $0.audioChangedAt) }, uniquingKeysWith: { first, _ in first })
        for entry in merged { // the last entry for an id wins
            // A recording in the library whose audio changed after the entry was written is used again: the entry is out
            // of date and counts for nothing, also as a step in the chain of another recording.
            if let later = changedAt[entry.id] ?? nil, later > entry.at { target[entry.id] = nil; continue }
            target[entry.id] = entry.into
        }
        return target.keys.reduce(into: [UUID: UUID]()) { result, id in
            if case .target(let end)? = chainEnd(of: id, in: target, library: library) { result[id] = end }
        }
    }

    private enum ChainEnd { case loop, target(UUID) }

    /// Follows A into B, B into C to the last recording. Nil when `id` has no entry. A loop gives `.loop` for every
    /// entry that leads into it: such an entry has no effect. A recording still in the library whose own entry is
    /// stale (it ends outside the library) is where the chain stops: its stale entry takes nothing away from it.
    private static func chainEnd(of id: UUID, in target: [UUID: UUID], library: Set<UUID>, seen: Set<UUID> = []) -> ChainEnd? {
        guard let next = target[id] else { return nil }
        if next == id || seen.contains(next) { return .loop }
        guard let deeper = chainEnd(of: next, in: target, library: library, seen: seen.union([id])) else { return .target(next) }
        if case .target(let end) = deeper, library.contains(next), !library.contains(end) { return .target(next) }
        return deeper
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
                        speaker: speaker, speakerGuessed: segment.speaker.map(recording.guessedSpeakerLabels.contains) ?? false,
                        isOwner: speaker.map(owner.isOwner) ?? false)
        }
    }

    /// The one check that the library folder exists. It never creates the folder.
    public static func requireLibraryFolder(_ root: URL) throws {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw LibraryExportError.noLibrary(root.path)
        }
    }

    /// Reads an existing library folder and builds the export. It changes nothing on disk, so it works while the app
    /// runs. A missing folder is an error and is not created. A folder with no `library.json` gives empty lists.
    /// A damaged `library.json` or `merged-recordings.json` throws: a silent loss would leave copies in the other program.
    public static func read(root: URL, now: Date = Date()) throws -> LibraryExport {
        try requireLibraryFolder(root)
        guard RecordingAccess(root: root).pendantHistoryAvailable else {
            throw LibraryExportError.unreadable("Restore the Pendant deletion and conversation history before exporting.")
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
    case noLibrary(String)
    public var errorDescription: String? {
        switch self {
        case .unreadable(let text): text
        case .noLibrary(let path): "no Pendant library at \(path)"
        }
    }
}
