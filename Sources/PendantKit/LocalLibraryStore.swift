import Foundation
import Domain

public enum LocalLibraryStoreError: Error, Equatable, Sendable {
    case duplicateRecording(UUID)
    case invalidMediaRelativePath(String)
    case recordingNotFound(UUID)
    case corruptStore
}

/// A caller-rooted, actor-isolated JSON library. Media is never created or
/// moved by this store; it may only be removed when its validated relative path
/// still resolves beneath the supplied root.
public actor LocalLibraryStore {
    private struct PersistedLibrary: Codable {
        var version: Int
        var recordings: [LibraryRecording]
    }

    private let rootURL: URL
    private let storeURL: URL
    private let lockURL: URL
    private var records: [UUID: LibraryRecording]
    /// Modification date of `library.json` when `records` was last in step with it.
    private var syncedModificationDate: Date?

    public init(rootURL: URL) throws {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: rootURL, withIntermediateDirectories: true)
        self.rootURL = rootURL.standardizedFileURL.resolvingSymlinksInPath()
        self.storeURL = self.rootURL.appendingPathComponent("library.json", isDirectory: false)
        self.lockURL = self.rootURL.appendingPathComponent("library.lock", isDirectory: false)
        self.records = try Self.loadRecords(from: storeURL)
        self.syncedModificationDate = Self.modificationDate(of: storeURL)
    }

    /// Reads `library.json` of an existing library folder and changes nothing: no folder, no lock file, no write.
    /// A missing `library.json` is an empty library; a file that cannot be read throws `corruptStore`. Safe while the
    /// app runs, because the app writes the file in one step.
    public static func readOnlyRecordings(in root: URL) throws -> [LibraryRecording] {
        Array(try loadRecords(from: root.appendingPathComponent("library.json", isDirectory: false)).values)
    }

    /// The same, and the bytes of the file, which tell whether anything changed. Nil when there is no `library.json`:
    /// the caller decides whether that can be right.
    public static func readOnlyLibrary(in root: URL) throws -> (recordings: [LibraryRecording], bytes: Data)? {
        let url = root.appendingPathComponent("library.json", isDirectory: false)
        let bytes: Data
        do { bytes = try Data(contentsOf: url) } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        } catch { throw LocalLibraryStoreError.corruptStore }
        return (try records(in: bytes).values.sorted { $0.id.uuidString < $1.id.uuidString }, bytes)
    }

    private static func loadRecords(from storeURL: URL) throws -> [UUID: LibraryRecording] {
        guard FileManager.default.fileExists(atPath: storeURL.path) else { return [:] }
        guard let data = try? Data(contentsOf: storeURL) else { throw LocalLibraryStoreError.corruptStore }
        return try records(in: data)
    }

    private static func records(in data: Data) throws -> [UUID: LibraryRecording] {
        do {
            let decoded = try JSONDecoder.libraryDecoder.decode(PersistedLibrary.self, from: data)
            guard decoded.version == 1 else { throw LocalLibraryStoreError.corruptStore }
            var loaded: [UUID: LibraryRecording] = [:]
            for recording in decoded.recordings {
                if let path = recording.mediaRelativePath {
                    try validateRelativePath(path)
                }
                guard loaded[recording.id] == nil else { throw LocalLibraryStoreError.corruptStore }
                loaded[recording.id] = recording
            }
            return loaded
        } catch let error as LocalLibraryStoreError {
            throw error
        } catch {
            throw LocalLibraryStoreError.corruptStore
        }
    }

    private static func modificationDate(of url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    /// Another process (the CLI, or the app) may have rewritten `library.json`. Reads pick
    /// that up; a file that no longer parses leaves the last good state in place.
    private func refreshIfChanged() {
        let onDisk = Self.modificationDate(of: storeURL)
        guard onDisk != syncedModificationDate, let loaded = try? Self.loadRecords(from: storeURL) else { return }
        records = loaded
        syncedModificationDate = onDisk
    }

    /// Runs a mutation under an exclusive file lock, starting from what is on disk, so two
    /// processes never overwrite each other's changes. Every mutation goes through here.
    private func locked<T>(_ body: () throws -> T) throws -> T {
        let descriptor = open(lockURL.path, O_CREAT | O_RDWR, 0o600)
        guard descriptor >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX) == 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { flock(descriptor, LOCK_UN) }
        records = try Self.loadRecords(from: storeURL)
        syncedModificationDate = Self.modificationDate(of: storeURL)
        return try body()
    }

    public func recordings() -> [LibraryRecording] {
        refreshIfChanged()
        return records.values.sorted { $0.updatedAt > $1.updatedAt }
    }

    public func allRecordings() -> [LibraryRecording] { recordings() }

    public func recording(id: UUID) -> LibraryRecording? {
        refreshIfChanged()
        return records[id]
    }

    /// It becomes Private when one of `sources`, whose audio it takes, is Private at this moment.
    @discardableResult
    public func create(_ recording: LibraryRecording, privateWith sources: Set<UUID> = []) throws -> LibraryRecording {
        try locked {
            guard records[recording.id] == nil else { throw LocalLibraryStoreError.duplicateRecording(recording.id) }
            var recording = recording
            if isPrivate(sources) { recording.setPrivate(true) }
            try applyUpsert(recording)
            return recording
        }
    }

    private func isPrivate(_ ids: Set<UUID>) -> Bool { ids.contains { records[$0]?.isPrivate == true } }

    /// The switch of the owner. `root` is the library folder. The mark also goes to the recording that has the audio of a
    /// merged one.
    public func setPrivate(_ on: Bool, id: UUID, root: URL) throws {
        try update(id: id) { $0.setPrivate(on) }
        if on { try markHolder(of: id, root: root) }
    }

    func markHolder(of id: UUID, root: URL) throws {
        guard let recording = recording(id: id), recording.isPrivate else { return }
        let entries = try MergedRecordings(root: root).entries
        guard MergedRecordings.isMergedAway(recording, entries: entries),
              let holder = MergedRecordings.holder(of: id, in: recordings(), entries: entries), !holder.isPrivate else { return }
        try update(id: holder.id) { $0.setPrivate(true) }
    }

    public func upsert(_ recording: LibraryRecording) throws {
        try locked { try applyUpsert(recording) }
    }

    private func applyUpsert(_ recording: LibraryRecording) throws {
        if let path = recording.mediaRelativePath { try Self.validateRelativePath(path) }
        let old = records[recording.id]
        records[recording.id] = recording
        do {
            try persist()
        } catch {
            if let old { records[recording.id] = old } else { records.removeValue(forKey: recording.id) }
            throw error
        }
    }

    /// Applies `change` to the latest stored copy of a recording (stamping `updatedAt`), so
    /// only the fields `change` touches are written. Prefer this over `upsert` whenever the
    /// caller's copy may be stale, for example after a long transcription or summary.
    @discardableResult
    public func update(id: UUID, privateWith sources: Set<UUID> = [], _ change: (inout LibraryRecording) -> Void) throws -> LibraryRecording {
        try locked {
            guard var recording = records[id] else { throw LocalLibraryStoreError.recordingNotFound(id) }
            change(&recording)
            if isPrivate(sources) { recording.setPrivate(true) }
            recording.updatedAt = Date()
            try applyUpsert(recording)
            return recording
        }
    }

    /// Changes several recordings in one write: all of them, or none. They come in the order of `ids`.
    public func update(ids: [UUID], _ change: (inout [LibraryRecording]) throws -> Void) throws {
        try locked {
            var all = try ids.map { id in
                guard let recording = records[id] else { throw LocalLibraryStoreError.recordingNotFound(id) }
                return recording
            }
            try change(&all)
            let old = records, now = Date()
            do {
                for var recording in all {
                    if let path = recording.mediaRelativePath { try Self.validateRelativePath(path) }
                    recording.updatedAt = now
                    records[recording.id] = recording
                }
                try persist()
            } catch {
                records = old
                throw error
            }
        }
    }

    public func delete(id: UUID) throws {
        try locked { try applyDelete(id: id) }
    }

    /// The end of a merge. A mark that came to `id` meanwhile goes to `holder`, which has its text, before the row is gone.
    func delete(id: UUID, mergedInto holder: UUID) throws {
        try locked {
            if isPrivate([id]), var recording = records[holder], !recording.isPrivate {
                recording.setPrivate(true)
                recording.updatedAt = Date()
                try applyUpsert(recording)
            }
            try applyDelete(id: id)
        }
    }

    /// Deletes it only if `condition` is true for what is stored now. Returns whether it did.
    func delete(id: UUID, if condition: @Sendable (LibraryRecording) -> Bool) throws -> Bool {
        try locked {
            guard let recording = records[id], condition(recording) else { return false }
            try applyDelete(id: id)
            return true
        }
    }

    private func applyDelete(id: UUID) throws {
        guard let recording = records[id] else { throw LocalLibraryStoreError.recordingNotFound(id) }
        var trashedURL: URL?
        var originalURL: URL?
        if let path = recording.mediaRelativePath {
            let mediaURL = try ownedMediaURL(for: path)
            if FileManager.default.fileExists(atPath: mediaURL.path) {
                let trash = rootURL.appendingPathComponent(".trash", isDirectory: true)
                    .appendingPathComponent("\(recording.id.uuidString)-\(mediaURL.lastPathComponent)")
                try FileManager.default.createDirectory(at: trash.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.moveItem(at: mediaURL, to: trash)
                trashedURL = trash
                originalURL = mediaURL
            }
        }
        records.removeValue(forKey: id)
        do {
            try persist()
        } catch {
            records[id] = recording
            if let trashedURL, let originalURL, FileManager.default.fileExists(atPath: trashedURL.path) {
                try? FileManager.default.createDirectory(at: originalURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? FileManager.default.moveItem(at: trashedURL, to: originalURL)
            }
            throw error
        }
        if let trashedURL { try? FileManager.default.removeItem(at: trashedURL) }
        if let path = recording.mediaRelativePath, let mediaURL = try? ownedMediaURL(for: path) {
            Self.removeExportDirectory(of: mediaURL)
        }
    }

    public func delete(_ id: UUID) throws { try delete(id: id) }

    /// Permanently deletes a recording's media file but keeps the recording: transcript,
    /// summary, tasks, notes and tags stay. The record is saved first, so a failed save
    /// deletes nothing. `pendantEncounterKey` is adopted if the recording has none yet.
    public func removeMedia(id: UUID, pendantEncounterKey: String? = nil) throws {
        try locked { try applyRemoveMedia(id: id, pendantEncounterKey: pendantEncounterKey) }
    }

    private func applyRemoveMedia(id: UUID, pendantEncounterKey: String?) throws {
        guard let recording = records[id] else { throw LocalLibraryStoreError.recordingNotFound(id) }
        guard let path = recording.mediaRelativePath else { return }
        let mediaURL = try ownedMediaURL(for: path)
        var updated = recording
        updated.mediaRelativePath = nil
        updated.updatedAt = Date()
        if updated.pendantEncounterKey == nil { updated.pendantEncounterKey = pendantEncounterKey }
        records[id] = updated
        do {
            try persist()
        } catch {
            records[id] = recording
            throw error
        }
        try? FileManager.default.removeItem(at: mediaURL)
        Self.removeExportDirectory(of: mediaURL)
    }

    /// Pendant audio lives in `<id>.wav.export/` beside a manifest. Removing only the WAV
    /// leaves a manifest without audio, which makes every later sync fail to re-export
    /// that encounter, so the whole export folder goes. A Mac capture's folder goes for another reason: its
    /// raw segments would keep the deleted sound on disk.
    private static func removeExportDirectory(of mediaURL: URL) {
        let directory = mediaURL.deletingLastPathComponent()
        // A Mac capture keeps its raw segments and manifest beside the audio, in a folder of its own.
        let isCapture = directory.deletingLastPathComponent().lastPathComponent == "MacCapture"
        if directory.lastPathComponent.hasSuffix(".wav.export") || isCapture { try? FileManager.default.removeItem(at: directory) }
    }

    /// Returns the safe on-disk location for a recording's media, if it has one.
    public func mediaURL(for recording: LibraryRecording) throws -> URL? {
        guard let path = recording.mediaRelativePath else { return nil }
        return try ownedMediaURL(for: path)
    }

    public func search(_ query: String) -> [LibrarySearchResult] {
        refreshIfChanged()
        let queryTokens = Self.tokens(query)
        guard !queryTokens.isEmpty else { return [] }

        return records.values.compactMap { recording in
            let fields: [(LibrarySearchField, Int, [String])] = [
                (.title, 12, Self.tokens(recording.title)),
                (.notes, 6, Self.tokens(recording.notes)),
                (.tags, 9, recording.tags.flatMap(Self.tokens)),
                (.transcript, 4, recording.transcriptSegments.flatMap { Self.tokens($0.text) }),
                (.generatedArtifact, 3, recording.generatedArtifacts.flatMap { Self.tokens($0.kind) + Self.tokens($0.text) })
            ]
            var matchedFields = Set<LibrarySearchField>()
            var score = 0
            var foundTokens = Set<String>()
            for (field, weight, words) in fields {
                let matchedCount = queryTokens.reduce(into: 0) { count, token in
                    if words.contains(token) {
                        count += 1
                        foundTokens.insert(token)
                    }
                }
                if matchedCount > 0 {
                    matchedFields.insert(field)
                    score += matchedCount * weight
                }
            }
            guard foundTokens.count == queryTokens.count else { return nil }
            return LibrarySearchResult(recording: recording, score: score, matchedFields: matchedFields)
        }.sorted {
            if $0.score != $1.score { return $0.score > $1.score }
            if $0.recording.updatedAt != $1.recording.updatedAt { return $0.recording.updatedAt > $1.recording.updatedAt }
            return $0.recording.id.uuidString < $1.recording.id.uuidString
        }
    }

    private func persist() throws {
        let library = PersistedLibrary(version: 1, recordings: records.values.sorted { $0.id.uuidString < $1.id.uuidString })
        let data = try JSONEncoder.libraryEncoder.encode(library)
        try data.write(to: storeURL, options: .atomic)
        syncedModificationDate = Self.modificationDate(of: storeURL)
    }

    private func ownedMediaURL(for relativePath: String) throws -> URL {
        try Self.validateRelativePath(relativePath)
        let candidate = rootURL.appendingPathComponent(relativePath, isDirectory: false).standardizedFileURL
        let resolved = candidate.resolvingSymlinksInPath()
        guard Self.isDescendant(resolved, of: rootURL) else {
            throw LocalLibraryStoreError.invalidMediaRelativePath(relativePath)
        }
        return candidate
    }

    private static func validateRelativePath(_ path: String) throws {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\\") else {
            throw LocalLibraryStoreError.invalidMediaRelativePath(path)
        }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.isEmpty, components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw LocalLibraryStoreError.invalidMediaRelativePath(path)
        }
    }

    private static func isDescendant(_ url: URL, of root: URL) -> Bool {
        let candidate = url.standardizedFileURL.pathComponents
        let base = root.standardizedFileURL.pathComponents
        return candidate.count > base.count && candidate.starts(with: base)
    }

    private static func tokens(_ text: String) -> [String] {
        var result: [String] = []
        var current = String.UnicodeScalarView()
        for scalar in text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current).unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                current.append(scalar)
            } else if !current.isEmpty {
                result.append(String(current))
                current.removeAll()
            }
        }
        if !current.isEmpty { result.append(String(current)) }
        return result
    }
}

private extension JSONEncoder {
    static var libraryEncoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }
}

private extension JSONDecoder {
    static var libraryDecoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }
}
