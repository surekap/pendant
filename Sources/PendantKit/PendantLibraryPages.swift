import Domain
import Foundation

/// Everything that decides which pages of the vault belong to which recording: the gap, the cuts and joins, the pages
/// the user deleted, and the recordings there are. The app makes every pipeline from one of these, so that the import,
/// the audio and a delete never use different rules.
public struct PendantLibraryPages: Sendable {
    public let vaultRootURL: URL
    public let encounterGapMilliseconds: UInt64
    public var boundaries: ConversationBoundaries
    public var deleted: DeletedEncounterRegistry
    /// All recordings in the library.
    public var library: [LibraryRecording]
    /// The raw files of known pages are checked for changes at the first import after launch, not at every one.
    public var checksOldFiles = true

    public init(vaultRootURL: URL, encounterGapMilliseconds: UInt64, boundaries: ConversationBoundaries,
                deleted: DeletedEncounterRegistry, library: [LibraryRecording]) {
        self.vaultRootURL = vaultRootURL
        self.encounterGapMilliseconds = encounterGapMilliseconds
        self.boundaries = boundaries
        self.deleted = deleted
        self.library = library
    }

    /// See `PendantPageLedger.changeCount`. Opens the vault.
    public func vaultChangeCount() throws -> Int { try PendantPageLedger.shared(rootURL: vaultRootURL).changeCount }

    public func validateHistory() throws {
        try boundaries.validateHistory()
        try deleted.validateHistory()
    }

    /// Opens the vault. `joining` looks at how things would be after joining at these pages.
    public func pipeline(joining keys: [String] = []) throws -> PendantVaultSessionPipeline {
        try boundaries.validateHistory()
        return try PendantVaultSessionPipeline(
            vaultRootURL: vaultRootURL,
            assembler: boundaries.assembler(encounterGapMilliseconds: encounterGapMilliseconds, afterJoining: keys),
            deleted: deleted, library: library, checksOldFiles: checksOldFiles)
    }

    /// Each of these cuts would start a recording of its own, and the pages between two cuts would be one recording. To
    /// look at before the cuts are stored.
    public func wouldCut(_ audio: ShownAudio, at cuts: [ShownAudio.Cut]) throws -> Bool {
        try boundaries.validateHistory()
        let assembler = boundaries.assembler(encounterGapMilliseconds: encounterGapMilliseconds, afterSplitting: cuts.map(\.pageKey))
        let pipeline = try PendantVaultSessionPipeline(
            vaultRootURL: vaultRootURL, assembler: assembler, deleted: deleted, library: library, checksOldFiles: checksOldFiles)
        let all = audio.pages + audio.newPages
        let starts = [0] + cuts.compactMap { cut in all.firstIndex { $0.stableKey == cut.pageKey } } + [all.count]
        guard starts.count == cuts.count + 2, zip(starts, starts.dropFirst()).allSatisfy(<) else { return false }
        let made = pipeline.encounterPages()
        return zip(starts, starts.dropFirst()).allSatisfy { made.contains(Array(all[$0..<$1])) }
    }
}

/// Deletes recordings, or only their audio, so that exactly the pages they showed go and no others.
///
/// For each recording, in this order: work out its pages; leave out the pages that another recording holds or may hold;
/// note the rest as deleted; delete the row (or its audio). Only after that may `removeDeletedPages` take the pages out
/// of the vault. A stop between two steps loses nothing: as long as the row is there its pages are kept and
/// imported, and once the row is gone its pages are in the list.
public struct RecordingDeletion: Sendable {
    public enum Part: Sendable { case recording, audioOnly }

    public struct Report: Sendable, Equatable {
        /// Recordings that are gone (or whose audio is).
        public var done: [UUID] = []
        /// Recordings whose delete failed: nothing of them has changed.
        public var failed: [UUID] = []
        /// Recordings that are gone, but whose pages stay (in part), because it is not certain which are theirs alone.
        public var pagesKept: [UUID] = []
        /// Recordings that have new pages at their end since the user saw them, and the pages that the user saw. Nothing
        /// of them has changed yet: cut the new pages off, then delete what is left with `expecting`.
        public var grown: [UUID: [PendantPageIdentity]] = [:]
        /// Recordings that are different in another way since the user saw them. Nothing of them has changed.
        public var changed: [UUID] = []
        /// A committed row with staged audio that still has to be removed.
        public var cleanupPending: [UUID] = []
        /// The list of deleted pages could not be saved, or the vault could not be opened. Nothing was deleted for it.
        public var problem: String?

        public init() {}

        /// What to tell the user, or nil when all went as asked.
        public func message(for part: Part) -> String? {
            var lines: [String] = []
            if let problem { lines.append(problem) }
            if !cleanupPending.isEmpty {
                lines.append("Removed from the library. Audio cleanup is pending. Check disk permissions and reopen Chinwaggle to retry.")
            }
            if !changed.isEmpty {
                lines.append("\(changed.count) recording(s) are different now: Pendant pages arrived, or they were joined with another recording. "
                    + (part == .recording ? "They were not deleted." : "The audio was kept.") + " Look at them again, then repeat.")
            }
            if !failed.isEmpty, problem == nil {
                lines.append(part == .recording ? "Could not delete \(failed.count) recording(s)."
                    : "Could not find out for certain which Pendant pages belong to this recording, or could not save the change. Its audio was kept.")
            }
            if !pagesKept.isEmpty {
                lines.append("Deleted, but it is not certain which stored Pendant pages belong only to \(pagesKept.count) recording(s). Those pages were kept, so this audio can come back as a new recording with the next sync.")
            }
            return lines.isEmpty ? nil : lines.joined(separator: " ")
        }
    }

    public static let registryProblem = "The list of deleted pages could not be saved, so nothing was deleted."
    public static let vaultProblem = "The stored Pendant pages could not be opened, so nothing was deleted."

    public static let privateProblem = "A Private recording was not deleted: it is not certain which stored Pendant pages belong to it, so its audio could come back without the mark. To delete it anyway, turn off Private first."

    public static let chosenPagesProblem = "Its Pendant pages are not exactly the ones you chose, so it was not deleted."

    let store: LocalLibraryStore
    public init(store: LocalLibraryStore) { self.store = store }

    /// `deleted` is the list to add to; the changed list comes back with the report. `pipeline` is nil when the vault
    /// could not be opened: then recordings from the Pendant are not deleted. With `expected`, a recording from the
    /// Pendant is deleted only if it has exactly these pages. With `shown`, the recordings as the user saw them, one from
    /// the Pendant is deleted only if its audio is still the same.
    public func delete(
        _ ids: [UUID], part: Part, expecting expected: [PendantPageIdentity]? = nil, shown: [LibraryRecording] = [], deleted: DeletedEncounterRegistry, pipeline: PendantVaultSessionPipeline?
    ) async -> (report: Report, deleted: DeletedEncounterRegistry) {
        var report = Report(), registry = deleted
        let all = await store.recordings()
        let map = pipeline?.pageMap()
        var holders = map.map { PageHolders(all, in: $0) }
        for id in ids {
            let old = shown.first { $0.id == id }
            guard let recording = all.first(where: { $0.id == id }) else {
                // Gone already. If another recording holds its audio now, the two were joined, and that one stays.
                if let old, case .pendant = old.source, old.mediaRelativePath != nil, let map, let holders,
                   map.pages(of: old).known?.contains(where: { holders.mayBeHeld($0.identity) }) == true { report.changed.append(id) }
                continue
            }
            var added: [DeletedPage] = []
            var kept = false
            if case .pendant = recording.source {
                guard deleted.damagedFile == nil, let map, holders != nil else {
                    report.problem = Self.vaultProblem
                    report.failed.append(id)
                    continue
                }
                if let old, old.mediaRelativePath != recording.mediaRelativePath {
                    if let audio = pipeline?.stillShown(of: [old])[0], !audio.newPages.isEmpty {
                        report.grown[id] = audio.pages
                    } else { report.changed.append(id) }
                    continue
                }
                let mine: [VaultPage]
                switch holders!.pages(of: id) {
                case .exact(let pages), .matched(let pages, _): mine = pages
                case .uncertain:
                    // Without the pages the audio would come back at once, so "delete the audio" must not pretend.
                    if part == .audioOnly { report.failed.append(id); continue }
                    mine = []
                    kept = true
                case nil: mine = map.pagesOfDeletedAudio(of: recording) // only its text is left
                }
                if let expected, mine.map(\.identity) != expected {
                    report.problem = Self.chosenPagesProblem
                    report.failed.append(id)
                    continue
                }
                var others = holders!
                others.release(id)
                let free = mine.filter { !others.mayBeHeld($0.identity) }
                if mine.contains(where: { !others.isHeld($0.identity) && others.mayBeHeld($0.identity) }) { kept = true }
                if kept, part == .recording, recording.isPrivate {
                    report.problem = Self.privateProblem
                    report.failed.append(id)
                    continue
                }
                do { added = try registry.insert(free.map(\.deleted)) } catch {
                    report.problem = Self.registryProblem
                    report.failed.append(id)
                    continue
                }
            }
            do {
                switch part {
                case .recording: try await store.delete(id: id)
                case .audioOnly: try await store.removeMedia(id: id)
                }
            } catch LocalLibraryStoreError.mediaCleanupPending {
                // The library committed. Keep the page tombstones and the inbox deletion mark.
                report.cleanupPending.append(id)
            } catch {
                // If this fails too, the pages stay: the recording is still there and holds them.
                try? registry.remove(added)
                report.failed.append(id)
                continue
            }
            holders?.release(id)
            report.done.append(id)
            if kept { report.pagesKept.append(id) }
        }
        return (report, registry)
    }
}
