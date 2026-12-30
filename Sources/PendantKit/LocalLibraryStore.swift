import Foundation
import Domain

public enum LocalLibraryStoreError: Error, Equatable, Sendable {
    case duplicateRecording(UUID)
    case invalidMediaRelativePath(String)
    case recordingNotFound(UUID)
    case corruptStore
    case mediaCleanupPending(UUID)
}

/// A caller-rooted, actor-isolated JSON library. Deletion stages owned media
/// under the library lock until the JSON commit decides whether to remove or restore it.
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

    public private(set) var cleanupPending = false

    public init(rootURL: URL) throws {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: rootURL, withIntermediateDirectories: true)
        self.rootURL = rootURL.standardizedFileURL.resolvingSymlinksInPath()
        self.storeURL = self.rootURL.appendingPathComponent("library.json", isDirectory: false)
        self.lockURL = self.rootURL.appendingPathComponent("library.lock", isDirectory: false)
        let root = self.rootURL, url = self.storeURL
        if fileManager.fileExists(atPath: MediaDeletion.journal(root).path) {
            let recovered = try Self.withLock(lockURL) {
                guard fileManager.fileExists(atPath: url.path) else { throw LocalLibraryStoreError.corruptStore }
                let rows = try Self.loadRecords(from: url)
                do { try MediaDeletion.recover(root, rows: rows) }
                catch LocalLibraryStoreError.mediaCleanupPending { return (rows, true) }
                return (rows, false)
            }
            self.records = recovered.0
            self.cleanupPending = recovered.1
        } else {
            self.records = try Self.loadRecords(from: url)
        }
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
    private static func withLock<T>(_ lockURL: URL, _ body: () throws -> T) throws -> T {
        let descriptor = open(lockURL.path, O_CREAT | O_RDWR, 0o600)
        guard descriptor >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX) == 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { flock(descriptor, LOCK_UN) }
        return try body()
    }

    private func locked<T>(_ body: () throws -> T) throws -> T {
        try Self.withLock(lockURL) {
            records = try Self.loadRecords(from: storeURL)
            syncedModificationDate = Self.modificationDate(of: storeURL)
            return try body()
        }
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
    public func update(id: UUID, privateWith sources: Set<UUID> = [], _ change: (inout LibraryRecording) throws -> Void) throws -> LibraryRecording {
        try locked {
            guard var recording = records[id] else { throw LocalLibraryStoreError.recordingNotFound(id) }
            try change(&recording)
            if isPrivate(sources) { recording.setPrivate(true) }
            recording.updatedAt = Date()
            try applyUpsert(recording)
            return recording
        }
    }

    /// Compare under the same file lock as the write. An outdated result must
    /// never even stamp updatedAt, which is also used for phone edit conflicts.
    public enum GeneratedWork: Sendable {
        case summary, cleanText, translation

        func matches(_ original: LibraryRecording, _ current: LibraryRecording) -> Bool {
            guard original.isPrivate == current.isPrivate,
                  original.mediaRelativePath == current.mediaRelativePath,
                  original.audioChangedAt == current.audioChangedAt else { return false }
            switch self {
            case .translation:
                return original.language == current.language && original.transcriptSegments == current.transcriptSegments
                    && original.englishSegments == current.englishSegments
            case .summary, .cleanText:
                guard original.visibleSegments == current.visibleSegments, original.speakerNames == current.speakerNames,
                      original.clockAnchors == current.clockAnchors, original.startedAt == current.startedAt,
                      original.notes == current.notes, original.languages == current.languages else { return false }
                if self == .cleanText { return original.latestCleanText == current.latestCleanText }
                return original.latestSummary == current.latestSummary && original.title == current.title
                    && original.decisions == current.decisions && original.openQuestions == current.openQuestions
                    && original.actionItems == current.actionItems
            }
        }
    }

    public struct StaleResult: Error, Sendable { public init() {} }

    @discardableResult
    public func applyGenerated(_ work: GeneratedWork, basedOn original: LibraryRecording,
                               _ change: (inout LibraryRecording) -> Void) throws -> LibraryRecording {
        // Match the precision of persisted dates, including nested artifacts and clock anchors.
        let snapshot = try JSONDecoder.libraryDecoder.decode(LibraryRecording.self, from: JSONEncoder.libraryEncoder.encode(original))
        return try update(id: original.id) { current in
            guard work.matches(snapshot, current) else { throw StaleResult() }
            change(&current)
        }
    }

    public enum Requeue: Sendable { case interrupted, failed }

    /// The candidates can be stale by the time we acquire library.lock.
    @discardableResult
    public func requeue(_ reason: Requeue, candidates: [UUID]) throws -> Int {
        guard !candidates.isEmpty else { return 0 }
        var count = 0
        try update(ids: Array(Set(candidates)), skippingMissing: true) { rows in
            for index in rows.indices {
                switch reason {
                case .interrupted: guard rows[index].processingState == .processing else { continue }
                case .failed: guard rows[index].processingState == .failed, rows[index].mediaRelativePath != nil else { continue }
                }
                rows[index].processingState = .captured
                count += 1
            }
        }
        return count
    }

    /// Changes several recordings in one write: all of them, or none. They come in the order of `ids`.
    public func update(ids: [UUID], _ change: (inout [LibraryRecording]) throws -> Void) throws {
        try update(ids: ids, skippingMissing: false, change)
    }

    private func update(ids: [UUID], skippingMissing: Bool, _ change: (inout [LibraryRecording]) throws -> Void) throws {
        try locked {
            var all = try ids.compactMap { id -> LibraryRecording? in
                if let row = records[id] { return row }
                if skippingMissing { return nil }
                throw LocalLibraryStoreError.recordingNotFound(id)
            }
            try change(&all)
            if skippingMissing { all.removeAll { records[$0.id] == $0 } }
            guard !all.isEmpty else { return }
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
            try removeRow(id: id)
        }
    }

    /// Deletes it only if `condition` is true for what is stored now. Returns whether it did.
    func delete(id: UUID, if condition: @Sendable (LibraryRecording) -> Bool) throws -> Bool {
        try locked {
            guard let recording = records[id], condition(recording) else { return false }
            try removeRow(id: id)
            return true
        }
    }

    /// For callers that only need to know whether the row is gone. The next deletion or start removes the staged sound.
    private func removeRow(id: UUID) throws {
        do { try applyDelete(id: id) } catch LocalLibraryStoreError.mediaCleanupPending {}
    }

    private func applyDelete(id: UUID) throws {
        guard let recording = records[id] else { throw LocalLibraryStoreError.recordingNotFound(id) }
        try commitRemoval(recording, replacement: nil)
    }

    /// The library write is the commit point. Before it, recovery restores the staged media.
    /// After it, recovery may only remove the staged copy, never a new file at the old path.
    private func commitRemoval(_ recording: LibraryRecording, replacement: LibraryRecording?) throws {
        let id = recording.id
        if FileManager.default.fileExists(atPath: MediaDeletion.journal(rootURL).path) {
            do { try MediaDeletion.recover(rootURL, rows: records) }
            catch { throw CocoaError(.fileWriteUnknown) } // This deletion has not started.
            cleanupPending = false
        }
        var staged: MediaDeletion?
        if let path = recording.mediaRelativePath {
            _ = try ownedMediaURL(for: path)
            staged = try MediaDeletion.stage(rootURL, id: id, path: path)
        }
        records[id] = replacement
        do { try persist() }
        catch {
            records[id] = recording
            try staged?.finish(rootURL, committed: false)
            throw error
        }
        if let staged {
            do {
                try DiskFlush.disk.writeOut(storeURL)
                try DiskFlush.disk.handOver(rootURL)
                try staged.finish(rootURL, committed: true)
            } catch {
                cleanupPending = true
                throw LocalLibraryStoreError.mediaCleanupPending(id)
            }
        }
    }

    public func delete(_ id: UUID) throws { try delete(id: id) }

    /// Permanently deletes a recording's media file but keeps the recording: transcript,
    /// summary, tasks, notes and tags stay. A failed save restores the staged media. `pendantEncounterKey` is adopted if the recording has none yet.
    public func removeMedia(id: UUID, pendantEncounterKey: String? = nil) throws {
        try locked { try applyRemoveMedia(id: id, pendantEncounterKey: pendantEncounterKey) }
    }

    private func applyRemoveMedia(id: UUID, pendantEncounterKey: String?) throws {
        guard let recording = records[id] else { throw LocalLibraryStoreError.recordingNotFound(id) }
        guard recording.mediaRelativePath != nil else { return }
        var updated = recording
        if updated.device == nil, updated.deviceName != updated.source.displayName { updated.device = updated.deviceName } // it may come from the path
        updated.mediaRelativePath = nil
        updated.updatedAt = Date()
        if updated.pendantEncounterKey == nil { updated.pendantEncounterKey = pendantEncounterKey }
        try commitRemoval(recording, replacement: updated)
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

    fileprivate static func validateRelativePath(_ path: String) throws {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\\") else {
            throw LocalLibraryStoreError.invalidMediaRelativePath(path)
        }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.isEmpty, components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw LocalLibraryStoreError.invalidMediaRelativePath(path)
        }
    }

    fileprivate static func isDescendant(_ url: URL, of root: URL) -> Bool {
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

/// One operation per library, serialized by library.lock. Only the UUID-named staged
/// item is disposable. The journal never authorizes deleting anything at the source.
struct MediaDeletion: Codable {
    let id: UUID
    let path: String
    let token: UUID

    static func journal(_ root: URL) -> URL { root.appendingPathComponent(".media-deletion.json") }

    private func locations(_ root: URL) throws -> (source: URL, staged: URL) {
        try LocalLibraryStore.validateRelativePath(path)
        let media = root.appendingPathComponent(path)
        let folder = media.deletingLastPathComponent()
        // A capture owns raw segments too. A Pendant export owns its manifest.
        let whole = folder.lastPathComponent.hasSuffix(".wav.export") || folder.deletingLastPathComponent().lastPathComponent == "MacCapture"
        let source = whole ? folder : media
        let trash = root.appendingPathComponent(".trash", isDirectory: true)
        guard LocalLibraryStore.isDescendant(source.resolvingSymlinksInPath(), of: root),
              trash.resolvingSymlinksInPath().path == trash.path,
              path.split(separator: "/").first != ".trash" else { throw LocalLibraryStoreError.invalidMediaRelativePath(path) }
        return (source, trash.appendingPathComponent(token.uuidString))
    }

    private static func exists(_ url: URL) throws -> Bool {
        var info = stat()
        if lstat(url.path, &info) == 0 { return true }
        if errno == ENOENT { return false }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    static func stage(_ root: URL, id: UUID, path: String) throws -> Self? {
        let entry = Self(id: id, path: path, token: UUID())
        let (source, staged) = try entry.locations(root)
        guard try exists(source) else { return nil }
        // A plain media path cannot authorize recursive deletion of a library folder.
        let info = try source.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        let plainFile = source.path == root.appendingPathComponent(path).path
        guard info.isSymbolicLink != true, !plainFile || info.isDirectory != true,
              !["json", "lock", "backup"].contains(source.pathExtension.lowercased()) else {
            throw LocalLibraryStoreError.invalidMediaRelativePath(path)
        }
        let trash = staged.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        guard try !exists(staged), try !exists(journal(root)) else { throw CocoaError(.fileWriteFileExists) }
        try JSONEncoder().encode(entry).write(to: journal(root), options: .atomic)
        try DiskFlush.disk.writeOut(journal(root))
        try DiskFlush.disk.handOver(root)
        // Atomic rename only. Never copy across volumes and then delete the original.
        guard rename(source.path, staged.path) == 0 else {
            let failure = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            try FileManager.default.removeItem(at: journal(root))
            throw failure
        }
        do {
            try DiskFlush.disk.handOver(trash)
            try DiskFlush.disk.handOver(source.deletingLastPathComponent())
        } catch {
            try entry.finish(root, committed: false)
            throw error
        }
        return entry
    }

    static func recover(_ root: URL, rows: [UUID: LibraryRecording]) throws {
        guard try exists(journal(root)) else { return }
        let entry = try JSONDecoder().decode(Self.self, from: Data(contentsOf: journal(root)))
        let committed = rows[entry.id]?.mediaRelativePath != entry.path
        do { try entry.finish(root, committed: committed) }
        catch {
            if committed { throw LocalLibraryStoreError.mediaCleanupPending(entry.id) }
            throw error
        }
    }

    func finish(_ root: URL, committed: Bool) throws {
        let (source, staged) = try locations(root)
        if try Self.exists(staged) {
            if committed { try FileManager.default.removeItem(at: staged) }
            else {
                guard try !Self.exists(source), rename(staged.path, source.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
                try DiskFlush.disk.handOver(source.deletingLastPathComponent())
            }
            try DiskFlush.disk.handOver(staged.deletingLastPathComponent())
        }
        try FileManager.default.removeItem(at: Self.journal(root))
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
