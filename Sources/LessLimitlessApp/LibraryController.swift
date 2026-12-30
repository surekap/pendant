import Combine
import Domain
import Foundation
import os
import PendantKit

/// What one import of the vault's pages into the library did.
struct PendantImportResult {
    /// Recordings the import created or lengthened.
    var count: Int
    /// Recordings the import created. A recording that only grew is not new.
    var created = 0
    /// Set when this import failed, wholly or in part.
    var error: String?
    /// The pages that this import, or the last one when nothing changed, looked at.
    var seen: [PendantPageIdentity]?
    /// Ask for another import then: pages wait for missing ones before them.
    var nextLook: Date?
}

@MainActor
final class LibraryController: ObservableObject {
    @Published private(set) var recordings: [LibraryRecording] = []
    @Published private(set) var searchResults: [LibrarySearchResult] = []
    @Published private(set) var errorMessage: String?
    /// Which person is the user. The same as `owner.json` on disk: it changes only after a save worked.
    @Published private(set) var ownerProfile: OwnerProfile
    @Published private(set) var activeRecordingID: UUID?
    /// What the app is busy with right now.
    @Published private(set) var activities: [Activity] = []
    private var isBackfillingClock = false
    /// The recording being transcribed, if any.
    var transcribingID: UUID? { activities.first { $0.kind == .transcribing }?.recordingID }
    @Published private(set) var transcriptionQueueTotal: Int?
    @Published private(set) var transcriptionQueueCompleted = 0
    private var isProcessingQueue = false
    /// Audio files (library-relative paths) that a transcription is reading right now. They are never deleted
    /// meanwhile; one that was replaced is deleted when the transcription ends.
    private var pathsInTranscription: [String: Int] = [:]
    private var supersededWhileInUse: Set<String> = []
    /// False until the first read of the library has finished.
    @Published private(set) var hasLoaded = false
    /// True while an import or a delete works out which pages belong to which recording. One at a time: each must see the
    /// result of the other.
    private var isChangingPages = false
    /// What the last good import was made from. Nil after launch and after a failed import, so the next sync imports.
    private var lastImport: (inputs: ImportInputs, at: Date, seen: [PendantPageIdentity], nextLook: Date?)?
    /// Pages come from the iPhone, so they can come in another order than they were recorded (`LatePages`).
    var waitsForLatePages = false
    private var hasCheckedOldFiles = false
    /// A message about a damaged file or a delete, shown as an alert until the user closes it.
    @Published var notice: String?
    /// The gap that splits the pendant's pages into recordings, as last used. It decides the names of the audio files,
    /// so audio made on demand must use the same one as the sync that imported the recording.
    var encounterGapMilliseconds = PendantSessionAssembler.defaultEncounterGapMilliseconds
    /// Audio being made from the vault's pages, by archive ID, so two askers wait for one build.
    private var audioBuilds: [String: Task<Bool, Never>] = [:]
    /// The most the folder of decoded pendant audio may hold. Older audio is made again from the vault when needed.
    private static let pendantAudioCacheBytes: Int64 = 200_000_000
    /// How many pages the last sync deleted because they belonged to no recording.
    /// True while a split or merge runs; background syncs and the transcription queue wait for it.
    @Published private var cutting = ExclusiveAction()
    var isCuttingConversations: Bool { cutting.isRunning }
    private var directoryWatcher: DispatchSourceFileSystemObject?
    private var reloadTask: Task<Void, Never>?
    /// What is known about the languages of a recording whose transcription failed, for the next attempt.
    private var languageAnswers: [UUID: LanguageAnswers] = [:]

    private let rootURL: URL
    private let store: LocalLibraryStore?
    private var deletedEncounters: DeletedEncounterRegistry
    /// Sound of all other devices. The Pendant has its page vault.
    let inbox: RecordingInbox
    private lazy var inboxImport: InboxImport? = store.flatMap { store in phoneChanges.map { InboxImport(inbox: inbox, store: store, log: $0) } }
    /// Recordings that got more sound after a person changed them.
    @Published private(set) var moreSound: Set<UUID> = []

    init() {
        // LESSLIMITLESS_LIBRARY: use another folder, for screenshots and tests, so the real library is never touched.
        let root = AppIdentity.libraryRoot()
        rootURL = root
        inbox = RecordingInbox(libraryFolder: root)
        ownerProfile = OwnerProfile.load(root: root)
        deletedEncounters = DeletedEncounterRegistry(fileURL: root.appendingPathComponent(DeletedEncounterRegistry.fileName))
        do { store = try LocalLibraryStore(rootURL: root) }
        catch { store = nil; errorMessage = "Could not open the local library" }
        noteDamagedFiles([deletedEncounters.damagedFile, ConversationBoundaries(fileURL: root.appendingPathComponent("conversation-boundaries.json")).damagedFile])
        if store != nil { watchLibraryDirectory() }
        Task.detached(priority: .utility) { LocalTranscriptionEngine.removeAbandonedFolders() }
        startup = Task {
            if await store?.cleanupPending == true {
                notice = "Audio cleanup is pending. Check disk permissions and reopen Chinwaggle to retry."
            }
            await reload()
            await recoverInterruptedWork()
        }
    }

    /// Keep the warning across launches until the original history has been restored.
    private func noteDamagedFiles(_ files: [URL?]) {
        let names = files.compactMap { $0?.lastPathComponent }
        guard !names.isEmpty else { return }
        notice = "A file of the library could not be read. Pendant import and cleanup are paused. Restore \(names.joined(separator: " and ")) from a trusted backup and reopen Chinwaggle."
    }

    /// Returns when no import, delete, cut or merge is running.
    private func waitForPageWork(alsoCutting: Bool) async {
        while isChangingPages || (alsoCutting && isCuttingConversations) { try? await Task.sleep(for: .milliseconds(100)) }
    }

    /// What decides which pages belong to which recording, as it is now.
    private func libraryPages(encounterGapMilliseconds: UInt64) async -> PendantLibraryPages {
        let boundaries = ConversationBoundaries(fileURL: boundariesURL)
        let historyOK = (try? deletedEncounters.validateHistory()) != nil
        noteDamagedFiles([historyOK ? nil : rootURL.appendingPathComponent(DeletedEncounterRegistry.fileName), boundaries.damagedFile])
        return PendantLibraryPages(vaultRootURL: vaultRootURL, encounterGapMilliseconds: encounterGapMilliseconds, boundaries: boundaries,
                                   deleted: deletedEncounters, library: await store?.recordings() ?? [])
    }

    /// The first load and the recovery of work that a quit interrupted.
    private var startup: Task<Void, Never>?

    /// Returns when the library has loaded and interrupted work is back in the queue.
    func waitForStartup() async { await startup?.value }

    /// Reloads when anything else (the `lesslimitless` CLI) rewrites `library.json`. The store
    /// replaces the file atomically, so a watch on the file itself would go stale; the
    /// directory sees every replacement. Our own saves trigger a harmless extra reload.
    private func watchLibraryDirectory() {
        let descriptor = open(rootURL.path, O_EVTONLY)
        guard descriptor >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: .write, queue: .main)
        source.setEventHandler { [weak self] in
            Task { @MainActor in self?.scheduleReload() }
        }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        directoryWatcher = source
    }

    private func scheduleReload() {
        reloadTask?.cancel()
        reloadTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            await self?.reload()
        }
    }

    /// The pages of deleted recordings.
    var deletedPages: DeletedEncounterRegistry { deletedEncounters }

    /// Nil when the library could not be opened.
    private lazy var phoneChanges: PhoneChangeLog? = store.map { PhoneChangeLog(store: $0, libraryFolder: rootURL) }

    /// Puts the changes that the iPhone sent into the library. A delete is the same one as in the Library view.
    func applyPhoneChanges(_ changes: [PhoneChange], encounterGapMilliseconds: UInt64, job: TranscriptionChoice?, summaryBackend: (any SummaryBackend)?) async throws -> [ChangeAnswer] {
        await waitForStartup()
        guard let phoneChanges else { throw LocalLibraryStoreError.corruptStore }
        let answers: [ChangeAnswer]
        do {
            answers = try await phoneChanges.apply(changes) { [weak self] recording in
                guard let self else { return .failed("The Mac app is closing.") }
                return await self.deleteForPhone(recording, encounterGapMilliseconds: encounterGapMilliseconds, job: job, summaryBackend: summaryBackend)
            }
        } catch {
            await reload()
            throw error
        }
        await reload()
        return answers
    }

    private func deleteForPhone(_ recording: LibraryRecording, encounterGapMilliseconds: UInt64, job: TranscriptionChoice?, summaryBackend: (any SummaryBackend)?) async -> PhoneDeleteOutcome {
        // An import can take a while, and a person can write something in that time.
        await waitForPageWork(alsoCutting: true)
        guard let now = await store?.recording(id: recording.id), now.isVersion(of: recording.updatedAt) else { return .changed }
        let result = await delete([recording], part: .recording, encounterGapMilliseconds: encounterGapMilliseconds, job: job, summaryBackend: summaryBackend)
        return PhoneDeleteOutcome(isDone: result.count == 1, message: result.message)
    }

    /// Where the library lives on disk, for "Show in Finder".
    var libraryFolder: URL { rootURL }

    func activity(for recordingID: UUID) -> Activity? {
        activities.first { $0.recordingID == recordingID }
    }

    private static let log = Logger(subsystem: AppIdentity.bundleIdentifier, category: "transcription")

    private func begin(_ kind: Activity.Kind, recording: UUID? = nil) -> UUID {
        let activity = Activity(kind: kind, recordingID: recording)
        activities.append(activity)
        return activity.id
    }

    /// Carries progress from the transcription thread back to the main actor without holding the controller.
    private final class ProgressRelay: @unchecked Sendable {
        private weak var controller: LibraryController?
        private let activity: UUID
        init(_ controller: LibraryController, activity: UUID) { self.controller = controller; self.activity = activity }
        func report(_ fraction: Double) {
            Task { @MainActor [controller, activity] in controller?.setProgress(fraction, for: activity) }
        }
        private let lock = NSLock()
        private var lastStage: String?
        /// Sets the stage text once per change; progress reports come many times a second.
        func stage(_ text: String?) {
            lock.lock(); defer { lock.unlock() }
            guard lastStage != text else { return }
            lastStage = text
            Task { @MainActor [controller, activity] in controller?.setStage(text, for: activity) }
        }
    }

    private func setStage(_ stage: String?, for activity: UUID) {
        if let index = activities.firstIndex(where: { $0.id == activity }) { activities[index].stage = stage }
    }

    private func setProgress(_ progress: Double, for activity: UUID) {
        if let index = activities.firstIndex(where: { $0.id == activity }) { activities[index].progress = progress }
    }

    private func end(_ activity: UUID) {
        activities.removeAll { $0.id == activity }
    }

    /// A transcription cut off by quitting leaves its recording marked as processing for good; at launch
    /// nothing is running, so put those back in the queue.
    private func recoverInterruptedWork() async {
        guard let store else { return }
        let ids = recordings.filter { $0.processingState == .processing }.map(\.id)
        do { try await store.requeue(.interrupted, candidates: ids) }
        catch { errorMessage = "Could not restore interrupted transcriptions." }
        await reload()
    }

    private var recapDirectory: URL { rootURL.appendingPathComponent("DayRecaps", isDirectory: true) }

    /// The whole library, whatever the Library view is searching for.
    /// False when the library could not be opened. Then no answer about a recording is right.
    var isOpen: Bool { store != nil }
    func allRecordings() async -> [LibraryRecording] { await store?.recordings() ?? [] }

    var access: RecordingAccess { RecordingAccess(root: rootURL) }
    private var hiddenIDs: Set<UUID> = []
    func shareVisible(_ row: LibraryRecording) -> Bool { !row.isPrivate && !hiddenIDs.contains(row.id) }

    func canShare(_ rows: [LibraryRecording]) -> Bool {
        do {
            try access.require(rows)
            return true
        } catch {
            notice = error.localizedDescription
            return false
        }
    }

    func protectedBackend(_ backend: any SummaryBackend, for rows: [LibraryRecording]) -> any SummaryBackend {
        if backend is AppleIntelligenceBackend { return backend }
        return backend.checking { [access] in try access.require(rows) }
    }

    /// Recaps are shareable, even when generated locally.
    func recordings(on day: Date) async -> [LibraryRecording] {
        ((try? access.shareable()) ?? []).filter { Calendar.current.isDate($0.startedAt, inSameDayAs: day) }
    }

    func dayRecap(for day: Date) -> DayRecap? {
        guard let recap = DayRecap.load(for: day, in: recapDirectory), let rows = try? access.shareable(),
              recap.isCurrent(in: rows) else { return nil }
        return recap
    }

    func writeDayRecap(for day: Date, backend: any SummaryBackend) async throws -> DayRecap? {
        let rows = await recordings(on: day).filter { $0.latestSummary != nil }
        let recap = try await DayRecap.write(rows, backend: protectedBackend(backend, for: rows))
        if let recap {
            try access.require(rows)
            guard recap.isCurrent(in: try access.shareable()) else { throw LocalLibraryStore.StaleResult() }
        }
        try recap?.save(for: day, in: recapDirectory)
        // Drops it again if one of its conversations was deleted while it was being written.
        await reload()
        return dayRecap(for: day)
    }

    func reload() async {
        guard let store else { hasLoaded = true; return }
        recordings = await store.recordings()
        hiddenIDs = (try? access.hiddenIDs(in: recordings)) ?? Set(recordings.map(\.id))
        DayRecap.prune(in: recapDirectory, keeping: recordings.filter(shareVisible))
        hasLoaded = true
    }

    func search(_ query: String) async {
        guard let store else { return }
        searchResults = query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? []
            : await store.search(query)
    }

    /// Saves only the fields the detail page edits, on top of the latest stored recording,
    /// so a stale page can never overwrite a newer transcript, summary or generated title. The Private mark has a switch.
    func saveEdits(of id: UUID, title: String, tags: [String], notes: String) async {
        guard let latest = recordings.first(where: { $0.id == id }),
              latest.title != title || latest.visibleTags != tags || latest.notes != notes else { return }
        let saved = await update(id, failure: "Could not save the recording") {
            $0.title = title
            $0.setTags(tags)
            $0.notes = notes
        }
        if saved, latest.title != title { await phoneChanges?.noteMacEdits([.title], of: id) }
    }

    /// The Private switch: other apps cannot get a private recording.
    func setPrivate(_ on: Bool, of id: UUID) async {
        guard let store else { return }
        do { try await store.setPrivate(on, id: id, root: rootURL) } catch { errorMessage = "Could not save the Private switch for all parts of this recording" }
        await reload()
    }

    /// Changes only the fields `change` touches, on top of the latest stored recording, so a
    /// slow job or a stale view can't overwrite what another writer (the CLI, a sync) saved.
    @discardableResult
    private func update(_ id: UUID, failure: String, _ change: (inout LibraryRecording) -> Void) async -> Bool {
        guard let store else { return false }
        do {
            try await store.update(id: id, change)
            await reload()
            return true
        } catch {
            errorMessage = failure
            return false
        }
    }

    /// Deletes recordings for good: the audio, the pendant pages they showed, and the text. The pages are remembered as
    /// deleted, so the pendant cannot send them back. `shown` is what the user saw when the dialog opened. Returns how
    /// many were deleted.
    @discardableResult
    func deleteRecordings(
        _ shown: [LibraryRecording], encounterGapMilliseconds: UInt64, job: TranscriptionChoice?, summaryBackend: (any SummaryBackend)?
    ) async -> Int {
        await delete(shown, part: .recording, encounterGapMilliseconds: encounterGapMilliseconds, job: job, summaryBackend: summaryBackend).count
    }

    /// Deletes only a recording's audio and the pendant pages it showed. Transcript, summary, tasks, notes and tags
    /// stay, and later syncs leave the recording alone.
    func deleteAudio(
        _ shown: LibraryRecording, encounterGapMilliseconds: UInt64, job: TranscriptionChoice?, summaryBackend: (any SummaryBackend)?
    ) async {
        guard shown.mediaRelativePath != nil else { return }
        await delete([shown], part: .audioOnly, encounterGapMilliseconds: encounterGapMilliseconds, job: job, summaryBackend: summaryBackend)
    }

    // ponytail: still one library.json rewrite per item inside the store;
    // fine at this size (26 KB). Batch it in LocalLibraryStore if libraries
    // ever get large.
    /// Deletes what the user saw. From a recording that has grown since, the new pages are cut off first: they stay as a
    /// recording of their own.
    @discardableResult
    private func delete(
        _ shown: [LibraryRecording], part: RecordingDeletion.Part, encounterGapMilliseconds: UInt64,
        job: TranscriptionChoice?, summaryBackend: (any SummaryBackend)?
    ) async -> (count: Int, message: String?) {
        let report = await delete(shown.map(\.id), part: part, shown: shown, encounterGapMilliseconds: encounterGapMilliseconds)
        guard !report.grown.isEmpty else { return (report.done.count, report.message(for: part)) }
        var count = report.done.count
        var problems = [report.message(for: part)].compactMap { $0 }
        for old in shown {
            guard let pages = report.grown[old.id] else { continue }
            await waitForPageWork(alsoCutting: true)
            guard await splitPieces(old, at: [], atEnd: true, deletesPiece: true, encounterGapMilliseconds: encounterGapMilliseconds, job: nil, summaryBackend: nil) != nil else {
                problems.append("“\(old.title)” has grown, and was not deleted. \(errorMessage ?? "")")
                continue
            }
            let second = await delete([old.id], part: part, expecting: pages, encounterGapMilliseconds: encounterGapMilliseconds)
            count += second.done.count
            if let problem = second.message(for: part) { problems.append("“\(old.title)”: \(problem)") }
        }
        if !problems.isEmpty { errorMessage = problems.joined(separator: " "); notice = errorMessage }
        restartQueue(job: job, summaryBackend: summaryBackend)
        return (count, problems.isEmpty ? nil : problems.joined(separator: " "))
    }

    /// The rules are in `RecordingDeletion`.
    private func delete(
        _ ids: [UUID], part: RecordingDeletion.Part, expecting: [PendantPageIdentity]? = nil, shown: [LibraryRecording] = [], encounterGapMilliseconds: UInt64
    ) async -> RecordingDeletion.Report {
        guard let store else { return .init() }
        await waitForPageWork(alsoCutting: true)
        isChangingPages = true
        let activity = begin(.deleting, recording: part == .audioOnly ? ids.first : nil)
        var pages = await libraryPages(encounterGapMilliseconds: encounterGapMilliseconds)
        let before = pages
        // A recording from the inbox gets its mark first, so that parts that come later cannot bring it back.
        let imported = Set(before.library.filter { if case .imported = $0.source { true } else { false } }.map(\.id))
        let marks = await inboxImport?.beginDeletion(ids.filter(imported.contains), as: part == .recording ? .deleted : .textOnly)
        let failed = marks?.failed ?? [], allowed = ids.filter { !failed.contains($0) }
        var result = await Task.detached(priority: .userInitiated) {
            await RecordingDeletion(store: store).delete(allowed, part: part, expecting: expecting, shown: shown, deleted: before.deleted, pipeline: try? before.pipeline())
        }.value
        var left: Set<UUID> = []
        if let marks { left = await inboxImport?.endDeletion(marks, done: result.report.done) ?? [] }
        result.report.failed += ids.filter(failed.contains)
        deletedEncounters = result.deleted
        isChangingPages = false
        if let message = result.report.message(for: part) { errorMessage = message; notice = message }
        if !left.isEmpty { errorMessage = "The disk did not take the change, so Chinwaggle will complete this deletion later" }
        if part == .recording { onDeleted?(before.library.filter { result.report.done.contains($0.id) }) }
        await reload()
        // The rows are gone now. Removing the pages from the raw vault takes seconds, so it goes on behind them, shown
        // in the sidebar. If it does not finish, the next import removes them after a day.
        pages.deleted = result.deleted
        pages.library = await store.recordings()
        setStage("Removing the pendant's pages", for: activity)
        let after = pages
        Task {
            let removed = await Task.detached(priority: .utility) { (try? after.pipeline().removeDeletedPages()) != nil }.value
            if !removed { errorMessage = "Could not remove all pendant pages from the vault. The next syncs try again." }
            end(activity)
        }
        return result.report
    }

    /// Gets the recordings that the user deleted for good. The live text of the same time must go too.
    var onDeleted: (([LibraryRecording]) -> Void)?

    private var vaultRootURL: URL { rootURL.appendingPathComponent("RawPageVault", isDirectory: true) }

    /// The audio file of a recording. A pendant recording's WAV is a cache of what the vault's pages decode to:
    /// when it is gone it is made again here, and the file is marked as used so pruning keeps it the longest.
    func mediaURL(for recording: LibraryRecording) async -> URL? {
        guard let store, let url = try? await store.mediaURL(for: recording) else { return nil }
        if !FileManager.default.fileExists(atPath: url.path) {
            if let path = recording.mediaRelativePath, Self.isInboxAudio(path) { return await rebuildInboxAudio(path, for: recording.id) ? url : nil }
            guard case .pendant = recording.source, await rebuildPendantAudio(at: url, for: recording.id, encounterKey: recording.pendantEncounterKey) else { return nil }
        }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return url
    }

    /// Decodes one pendant encounter's pages into the WAV `url` names (`PendantAudio/<archiveID>.wav.export/audio.wav`).
    private func rebuildPendantAudio(at url: URL, for recordingID: UUID, encounterKey: String?) async -> Bool {
        let folder = url.deletingLastPathComponent().lastPathComponent
        guard folder.hasSuffix(".wav.export") else { return false }
        let archiveID = String(folder.dropLast(".wav.export".count))
        if let running = audioBuilds[archiveID] { return await running.value }
        let wavRootURL = rootURL.appendingPathComponent("PendantAudio", isDirectory: true)
        let build = Task { @MainActor () -> Bool in
            let activity = begin(.preparingAudio, recording: recordingID)
            defer { end(activity); audioBuilds[archiveID] = nil }
            let pages = await libraryPages(encounterGapMilliseconds: encounterGapMilliseconds)
            return await Task.detached(priority: .userInitiated) {
                (try? pages.pipeline().exportEncounter(archiveID: archiveID, wavRootURL: wavRootURL, encounterKey: encounterKey)) != nil
            }.value
        }
        audioBuilds[archiveID] = build
        let done = await build.value
        if !done { errorMessage = "Could not make this recording's audio from the pendant's stored pages" }
        return done
    }

    private static func isInboxAudio(_ path: String) -> Bool { path.hasPrefix(RecordingInbox.audioFolderName + "/") }

    private func rebuildInboxAudio(_ path: String, for id: UUID) async -> Bool {
        if let running = audioBuilds[path] { return await running.value }
        let build = Task { @MainActor () -> Bool in
            let activity = begin(.preparingAudio, recording: id)
            defer { end(activity); audioBuilds[path] = nil }
            return (try? await inbox.makeAudioAgain(of: id, path: path)) != nil
        }
        audioBuilds[path] = build
        let done = await build.value
        if !done { errorMessage = "Could not make this recording's audio from its stored parts" }
        return done
    }

    /// The same for the sound of the inbox, with a limit of its own.
    private func pruneInboxAudio() async {
        guard let removable = try? await inbox.removableAudio() else { return }
        let inUse = Set(pathsInTranscription.keys), limit = Self.pendantAudioCacheBytes, root = rootURL
        await Task.detached(priority: .utility) {
            let fm = FileManager.default, recent = Date().addingTimeInterval(-600)
            var entries: [(path: String, bytes: Int64, used: Date)] = removable.compactMap { path in
                guard let values = try? fm.attributesOfItem(atPath: root.appendingPathComponent(path).path) else { return nil }
                return (path, (values[.size] as? NSNumber)?.int64Value ?? 0, values[.modificationDate] as? Date ?? .distantPast)
            }
            var total = entries.reduce(Int64(0)) { $0 + $1.bytes }
            entries.sort { $0.used < $1.used }
            for entry in entries where total > limit && entry.used < recent && !inUse.contains(entry.path) {
                if (try? fm.removeItem(at: root.appendingPathComponent(entry.path))) != nil { total -= entry.bytes }
            }
        }.value
    }

    /// Puts what came into the inbox into the library. Nil when the library is not open. Never at the same time as a deletion.
    func importInbox() async -> InboxImport.Result? {
        await waitForStartup()
        guard let store, let inboxImport else { return nil }
        await waitForPageWork(alsoCutting: true)
        isChangingPages = true
        let result = await inboxImport.run()
        isChangingPages = false
        await inboxChanged(result.oldAudio, in: store)
        return result
    }

    /// The sound that came after a person changed the recording. The text is made again; what the person wrote stays.
    func addMoreSound(to id: UUID, job: TranscriptionChoice?, summaryBackend: (any SummaryBackend)?) async {
        guard let store, let inboxImport else { return }
        await waitForPageWork(alsoCutting: true)
        isChangingPages = true
        var old: String?
        do { old = try await inboxImport.addMoreSound(to: id) } catch { errorMessage = "Could not add the new sound to this recording" }
        isChangingPages = false
        await inboxChanged([old].compactMap { $0 }, in: store)
        restartQueue(job: job, summaryBackend: summaryBackend)
    }

    private func inboxChanged(_ oldAudio: [String], in store: LocalLibraryStore) async {
        await reload()
        let current = await store.recordings()
        for path in oldAudio { removeSupersededExport(path, keeping: current) }
        moreSound = Set(((try? await inbox.states(rows: Set(current.map(\.id)))) ?? []).filter(\.hasMoreSound).map(\.id))
    }

    /// What the inbox knows about a file that a person wants to import. Throws when nobody can say it now.
    func before(_ file: SoundFile) async throws -> ImportDraft.Before {
        await waitForStartup()
        guard let store else { throw LocalLibraryStoreError.corruptStore }
        return ImportDraft.before(try await inbox.state(of: ImportPlan.id(of: file.sha256), rows: Set(store.recordings().map(\.id))), of: file.sha256)
    }

    /// Into the inbox. `InboxController` brings it into the library.
    func takeFile(_ url: URL, plan: ImportPlan, again: Bool) async throws {
        await waitForStartup()
        guard let store, let inboxImport else { throw LocalLibraryStoreError.corruptStore }
        try await inbox.take(url, plan: plan, again: again, rows: Set(store.recordings().map(\.id)), importAgain: inboxImport.importAgain)
    }

    /// Files whose import a stop of the app cut off.
    func finishFiles() async {
        await waitForStartup()
        if store != nil { await inbox.finishFiles() }
    }

    /// For rows that an older app deleted.
    func importAgain(_ id: UUID) async throws {
        await waitForStartup()
        guard let inboxImport else { throw CocoaError(.fileReadUnknown) }
        try await inboxImport.importAgain(id)
    }

    /// For the iPhone. Throws while the library is not open: then nobody can say what is in it.
    func inboxStates() async throws -> RecordingStates {
        await waitForStartup()
        guard let store else { throw LocalLibraryStoreError.corruptStore }
        return RecordingStates(recordings: try await inbox.states(rows: Set(store.recordings().map(\.id))))
    }

    /// Deletes the decoded audio that was used longest ago until the folder is under the limit. Only audio that can be
    /// made again from the vault is deleted, and nothing used in the last ten minutes.
    func prunePendantAudio() async {
        await pruneInboxAudio()
        let wavRootURL = rootURL.appendingPathComponent("PendantAudio", isDirectory: true)
        let pages = await libraryPages(encounterGapMilliseconds: encounterGapMilliseconds)
        let limit = Self.pendantAudioCacheBytes
        let inUse = Set(pathsInTranscription.keys.map { URL(fileURLWithPath: $0).deletingLastPathComponent().lastPathComponent })
        await Task.detached(priority: .utility) {
            let fm = FileManager.default
            guard let folders = try? fm.contentsOfDirectory(at: wavRootURL, includingPropertiesForKeys: nil) else { return }
            var entries: [(url: URL, bytes: Int64, used: Date)] = []
            for folder in folders where folder.lastPathComponent.hasSuffix(".wav.export") && !folder.lastPathComponent.hasPrefix(".") {
                let files = (fm.enumerator(at: folder, includingPropertiesForKeys: [.totalFileAllocatedSizeKey]))?.compactMap { $0 as? URL } ?? []
                let bytes = files.reduce(Int64(0)) { $0 + Int64((try? $1.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?.totalFileAllocatedSize ?? 0) }
                let used = (try? folder.appendingPathComponent("audio.wav").resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                entries.append((folder, bytes, used))
            }
            var total = entries.reduce(Int64(0)) { $0 + $1.bytes }
            guard total > limit,
                  let pipeline = try? pages.pipeline() else { return }
            let rebuildable = pipeline.rebuildableArchiveIDs()
            let recent = Date().addingTimeInterval(-600)
            for entry in entries.sorted(by: { $0.used < $1.used }) where total > limit {
                let id = String(entry.url.lastPathComponent.dropLast(".wav.export".count))
                guard entry.used < recent, rebuildable.contains(id), !inUse.contains(entry.url.lastPathComponent) else { continue }
                if (try? fm.removeItem(at: entry.url)) != nil { total -= entry.bytes }
            }
        }.value
    }

    /// Works out the recordings in the pendant pages sitting in the raw vault (their audio is decoded when first needed)
    /// and registers ones not already in the library. Safe to call repeatedly:
    /// sessions already present (matched by their derived archive path) are skipped.
    @discardableResult
    func syncPendant(deviceName: String, encounterGapMilliseconds: UInt64 = PendantSessionAssembler.defaultEncounterGapMilliseconds) async -> PendantImportResult {
        // The error of this import alone. `errorMessage` is shared with everything else that runs, so it cannot say
        // whether this import went well; it is still set, for the screen.
        var importError: String?
        func fail(_ message: String) { importError = message; errorMessage = message }
        guard let store else { return PendantImportResult(count: 0, error: errorMessage ?? "Could not open the local library") }
        // The recordings known so far decide which sessions are new. Before the first read of library.json that
        // list is empty, so an import would register every session again as a new recording.
        if !hasLoaded { _ = await $hasLoaded.values.first(where: { $0 }) }
        guard hasLoaded else { return PendantImportResult(count: 0, error: "The library did not load") }
        // One import at a time: two at once could each create the same new recording.
        await waitForPageWork(alsoCutting: false)
        isChangingPages = true
        defer { isChangingPages = false }
        self.encounterGapMilliseconds = encounterGapMilliseconds
        errorMessage = nil // an old failure must not be reported as this sync's result
        var pages = await libraryPages(encounterGapMilliseconds: encounterGapMilliseconds)
        let vaultChanges: Int
        do {
            let current = pages
            vaultChanges = try await Task.detached(priority: .utility) {
                try current.validateHistory()
                return try current.vaultChangeCount()
            }.value
        } catch {
            fail("The stored Pendant pages could not be opened, so nothing was imported. The next sync tries again.")
            return PendantImportResult(count: 0, error: importError)
        }
        if let lastImport, Date().timeIntervalSince(lastImport.at) < ImportInputs.validSeconds,
           lastImport.nextLook.map({ Date() < $0 }) ?? true, lastImport.inputs == ImportInputs(pages, vaultChanges: vaultChanges) {
            return PendantImportResult(count: 0, error: nil, seen: lastImport.seen, nextLook: lastImport.nextLook)
        }
        lastImport = nil
        pages.checksOldFiles = !hasCheckedOldFiles
        let report: PendantLibrarySyncReport
        var marks: PrivateImport
        let lookedAt = Date(), waits = waitsForLatePages
        do {
            // Audio deleted by an older version: its pages were not noted then, and would come back now.
            let before = pages
            let unnoted = try await Task.detached(priority: .utility) { try before.pipeline().unnotedPagesOfDeletedAudio() }.value
            do { try deletedEncounters.insert(unnoted) } catch {
                fail("The list of deleted pages could not be saved, so nothing was imported.")
                return PendantImportResult(count: 0, error: importError)
            }
            pages.deleted = deletedEncounters
            let now = pages
            (report, marks) = try await Task.detached(priority: .utility) {
                let pipeline = try now.pipeline()
                // Only pages that the user deleted are removed. Silent pages stay on the Mac.
                _ = try? pipeline.removeDeletedPages(receivedBefore: Date().addingTimeInterval(-86_400))
                let report = pipeline.describeForLibrary(waitingAt: waits ? lookedAt : nil)
                return (report, pipeline.privateImport(of: report.exportedSessions, into: now.library) { Self.plausibleStart(of: $0) })
            }.value
        } catch {
            fail("Could not sync pendant pages to the library")
            return PendantImportResult(count: 0, error: importError)
        }

        var known = pages.library
        let merges = MergedRecordings(root: rootURL)
        let mergeEntries = try? merges.entries
        /// The recordings that the first one took the audio from keep their rows, with their notes and tags. They are noted as merged, so that the
        /// export does not give their text twice.
        func noteLeftovers(_ leftovers: [LibraryRecording], into target: UUID) {
            let ids = MergedRecordings.unnoted(leftovers, into: target, entries: mergeEntries ?? [])
            guard !ids.isEmpty else { return }
            do { try merges.addAll(ids, into: target) } catch {
                fail("Two recordings now hold the same audio, and this could not be noted in \(MergedRecordings.fileName).")
            }
        }
        var nextLook = report.nextLook
        var removedLeftovers = false
        /// A row that exists only because pages before it came too late, and that nobody changed, goes.
        func removeLeftovers(_ leftovers: [LibraryRecording], into holder: UUID, of session: PendantLibraryExportedSession) async {
            guard waits, importError == nil, let phoneChanges, !leftovers.isEmpty else { return }
            let free = leftovers.filter { recording in recording.mediaRelativePath.map { pathsInTranscription[$0] == nil } ?? true && !activities.contains { $0.recordingID == recording.id } }
            // One that is being transcribed now goes a little later.
            if free.count < leftovers.count { nextLook = min(nextLook ?? .distantFuture, Date().addingTimeInterval(600)) }
            let result = await LateLeftovers(store: store, log: phoneChanges).remove(free, into: holder, in: session, pages: pages)
            if result.waits { nextLook = min(nextLook ?? .distantFuture, Date().addingTimeInterval(1_800)) }
            let gone = result.removed
            known.removeAll { gone.contains($0.id) }
            if !gone.isEmpty { removedLeftovers = true }
        }
        var importedCount = 0
        var createdCount = 0
        for session in marks.sessions {
            let relative = session.mediaRelativePath
            let plausibleStart = Self.plausibleStart(of: session)
            let ended = session.latestTimestampMilliseconds.flatMap { Self.plausibleDate(fromMilliseconds: $0) }
            // A new recording starts at its first sound. The first page can hold only log entries, and its time
            // is the one used to find an existing recording (`plausibleStart`), so the two are kept apart.
            let firstSound = session.firstAudioTimestampMilliseconds.flatMap { Self.plausibleDate(fromMilliseconds: $0) }

            // The same encounter, imported by an earlier sync, that has since grown: its
            // audio archive has a new ID, but it is still one recording. Update it in place
            // (keeping notes, tags, title and tasks) and re-transcribe the longer audio.
            let anchors = Self.clockAnchors(from: session.pageOffsets)
            let target = session.target(in: known, startedAt: plausibleStart)
            if case .existing(let existing, let leftovers) = target {
                let grew = existing.mediaRelativePath != relative
                // It stands on its own here, so an old note that another recording has its audio is out of date.
                let separated = MergedRecordings.isMergedAway(existing, entries: mergeEntries ?? [])
                if !grew {
                    noteLeftovers(leftovers, into: existing.id)
                    await removeLeftovers(leftovers, into: existing.id, of: session)
                }
                guard grew || separated || existing.pendantEncounterKey == nil || (existing.clockAnchors.isEmpty && !anchors.isEmpty) else { continue }
                // Pages that can no longer be read (a changed or missing file) make the new export shorter than the
                // one the recording has. The old audio still holds them, so keep it rather than lose them.
                if grew, session.lostPages > 0, !existing.clockAnchors.isEmpty, anchors.count < existing.clockAnchors.count {
                    fail("\(session.lostPages) page(s) of a recording could not be read, so its audio was left as it was.")
                    removeSupersededExport(relative, keeping: known)
                    marks.failed(session, in: await store.recordings())
                    continue
                }
                // It is Private, and a part of its audio could not be saved elsewhere yet. The next import does both.
                if grew, !marks.mayChange(existing.id) { continue }
                do {
                    let updated = try await store.update(id: existing.id, privateWith: grew ? marks.sources(of: session) : []) { latest in
                        latest.pendantEncounterKey = session.encounterKey
                        latest.clockAnchors = anchors // the pages and their times, now that the audio may have grown
                        if separated { latest.audioChangedAt = Date() }
                        if grew {
                            latest.mediaRelativePath = relative
                            latest.markAudioChanged() // the text export waits for it to settle
                            latest.endedAt = ended ?? existing.endedAt
                            // The audio only grew at its end when its first pages are unchanged: then the transcript is
                            // still right for them and only the new part is transcribed. Otherwise start over.
                            if !ClockAnchor.extends(existing.clockAnchors, by: anchors) || existing.transcriptSegments.isEmpty {
                                latest.transcribedThrough = nil
                                // Until then, the lines (and what is hidden) stay at the moment they were said.
                                latest.transcriptSegments = ClockAnchor.move(latest.transcriptSegments, from: existing.clockAnchors, to: anchors)
                                latest.englishSegments = ClockAnchor.move(latest.englishSegments, from: existing.clockAnchors, to: anchors)
                            }
                        }
                    }
                    if let index = known.firstIndex(where: { $0.id == existing.id }) { known[index] = updated }
                    if grew {
                        noteLeftovers(leftovers, into: existing.id)
                        await removeLeftovers(leftovers, into: existing.id, of: session)
                        importedCount += 1
                        removeSupersededExport(existing.mediaRelativePath, keeping: known)
                    }
                } catch {
                    fail("Could not update a pendant recording in the library")
                    marks.failed(session, in: await store.recordings())
                }
                continue
            }

            guard target == .new else { continue }
            let recording = LibraryRecording(
                title: "Pendant recording",
                source: .pendant(deviceName: deviceName),
                mediaRelativePath: relative,
                startedAt: firstSound ?? plausibleStart ?? Date(),
                endedAt: ended,
                createdAt: lookedAt, // a page that arrives from now on is not in it
                processingState: .captured,
                clockAnchors: anchors,
                pendantEncounterKey: session.encounterKey,
                audioChangedAt: Date()
            )
            do {
                known.append(try await store.create(recording, privateWith: marks.sources(of: session)))
                importedCount += 1
                createdCount += 1
            } catch {
                fail("Could not register a pendant recording in the library")
                marks.failed(session, in: await store.recordings())
            }
        }
        hasCheckedOldFiles = true
        if importError == nil {
            lastImport = (ImportInputs(await libraryPages(encounterGapMilliseconds: encounterGapMilliseconds), vaultChanges: vaultChanges), Date(), report.seenPages, nextLook)
        }
        if importedCount > 0 || removedLeftovers { await reload() }
        await prunePendantAudio()
        return PendantImportResult(count: importedCount, created: createdCount, error: importError, seen: report.seenPages, nextLook: nextLook)
    }

    /// Deletes the audio export a recording just moved off, unless another recording
    /// still points at it. The newer export holds the same audio plus more.
    private func removeSupersededExport(_ relativePath: String?, keeping recordings: [LibraryRecording]) {
        guard let relativePath, !recordings.contains(where: { $0.mediaRelativePath == relativePath }) else { return }
        guard pathsInTranscription[relativePath] == nil else {
            supersededWhileInUse.insert(relativePath)
            return
        }
        if Self.isInboxAudio(relativePath) {
            try? FileManager.default.removeItem(at: rootURL.appendingPathComponent(relativePath))
            return
        }
        let directory = rootURL.appendingPathComponent(relativePath).deletingLastPathComponent()
        guard directory.lastPathComponent.hasSuffix(".wav.export"), directory.deletingLastPathComponent().lastPathComponent == "PendantAudio" else { return }
        try? FileManager.default.removeItem(at: directory)
    }

    func registerCapture(directory: URL, request: MacAudioCaptureRequest) async {
        guard let store else { return }
        let standardized = directory.standardizedFileURL
        let rootPath = rootURL.standardizedFileURL.path.hasSuffix("/") ? rootURL.standardizedFileURL.path : rootURL.standardizedFileURL.path + "/"
        guard standardized.path.hasPrefix(rootPath) else {
            errorMessage = "Capture was outside the local library root"
            return
        }
        let source: RecordingSource
        switch request.source {
        case .systemAudio: source = .systemAudio
        case .application(let application): source = .macApplication(name: application.name)
        }
        let activity = begin(.saving)
        defer { end(activity) }
        do {
            let asset = try await CaptureFinalizer.finalize(directory: standardized)
            let relative = String(asset.standardizedFileURL.path.dropFirst(rootPath.count))
            // The capture started when its first segment did, not now; times of day in the transcript count from there.
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let manifest = (try? Data(contentsOf: standardized.appendingPathComponent("manifest.json")))
                .flatMap { try? decoder.decode(MacAudioCaptureManifest.self, from: $0) }
            let started = manifest?.segments.filter { $0.track == "screen" }.map(\.startedAt).min() ?? manifest?.createdAt ?? Date()
            let recording = LibraryRecording(
                title: captureTitle(for: request),
                source: source,
                mediaRelativePath: relative,
                startedAt: started,
                endedAt: Date(),
                processingState: .captured,
                tags: ["Mac Capture"]
            )
            try await store.create(recording)
            await reload()
        } catch {
            errorMessage = "Could not finalize captured audio for the library"
        }
    }

    /// `incremental`: when the audio only grew at its end since the transcript was made, transcribe just the new
    /// part and keep the lines before it (with the user's edits and speaker names). "Transcribe Again" is not incremental.
    func transcribe(_ recording: LibraryRecording, job choice: TranscriptionChoice, incremental: Bool = false) async {
        if !choice.allowsPrivate, !canShare([recording]) { return }
        // From here until it ends, nothing may delete the audio this transcription reads.
        let startedPath = recording.mediaRelativePath
        if let startedPath { pathsInTranscription[startedPath, default: 0] += 1 }
        defer { if let startedPath { releaseTranscriptionPath(startedPath) } }
        guard let store, let storedURL = await mediaURL(for: recording), !storedURL.hasDirectoryPath else {
            if let store, recording.processingState == .captured {
                _ = try? await store.update(id: recording.id) {
                    if $0.processingState == .captured { $0.processingState = TranscriptionPolicy.stateAfterFailure(startedPath: startedPath, latestPath: $0.mediaRelativePath) }
                }
                await reload()
            }
            errorMessage = "Transcription could not open the recording’s audio. Try syncing again."
            return
        }
        do { try await store.update(id: recording.id) { $0.processingState = .processing; $0.skipTranscription = false }; await reload() }
        catch { errorMessage = "Could not queue transcription"; return }
        let activity = begin(.transcribing, recording: recording.id)
        defer { end(activity) }

        // whisper.cpp and the rest read 16-bit WAV; a Mac capture (M4A) gets a temporary one.
        do {
            try await AudioFiles.withPCMWAV(storedURL) { wav in
                await runTranscription(of: recording, with: choice, incremental: incremental, mediaURL: wav, activity: activity)
            }
        } catch {
            _ = try? await store.update(id: recording.id) {
                $0.processingState = TranscriptionPolicy.stateAfterFailure(startedPath: startedPath, latestPath: $0.mediaRelativePath)
            }
            errorMessage = "Transcription failed: the audio could not be read"
            await reload()
        }
    }

    private func releaseTranscriptionPath(_ path: String) {
        let left = (pathsInTranscription[path] ?? 1) - 1
        if left > 0 { pathsInTranscription[path] = left; return }
        pathsInTranscription[path] = nil
        // The import moved this recording to new audio while it was being read. Now the old file can go.
        // `recordings` can be older than the store (an import may have just moved a recording onto this path), so
        // the decision uses the store's own list.
        guard supersededWhileInUse.remove(path) != nil, let store else { return }
        Task { @MainActor [weak self] in
            let current = await store.recordings()
            self?.removeSupersededExport(path, keeping: current)
        }
    }

    private func runTranscription(of recording: LibraryRecording, with choice: TranscriptionChoice, incremental: Bool, mediaURL: URL, activity: UUID) async {
        guard let store else { return }
        let audioSeconds = WAVInfo.seconds(of: mediaURL)
        let tailStart: TimeInterval? = {
            guard incremental, let through = recording.transcribedThrough, let total = audioSeconds,
                  !recording.transcriptSegments.isEmpty, total > through + 5 else { return nil }
            return recording.transcriptSegments.tailStart(after: through)
        }()

        do {
            let transcribed: (segments: [TranscriptSegment], language: String?, speakers: [SpeakerSpan]?)
            switch choice {
            case .local(let job):
                transcribed = try await transcribeLocally(job: job, recordingID: recording.id, mediaURL: mediaURL, tailStart: tailStart, audioSeconds: audioSeconds, activity: activity)
            case .online(let backend, let spokenLanguages):
                let checked = backend.checking { [access] in try access.require([recording]) }
                transcribed = try await transcribeOnline(checked, spokenLanguages: spokenLanguages, mediaURL: mediaURL, tailStart: tailStart, activity: activity)
            }
            // Telling voices apart is a bonus: when it fails (no network for the first model download, an odd file),
            // the transcript is kept without speakers rather than failing the recording.
            var segments = transcribed.segments
            var spanPrints: [String: [Float]] = [:]
            var spanList: [SpeakerSpan]?
            // Incremental: the lines before the new part stay as they are when the result is saved; only new lines are added.
            if let tailStart { segments = segments.filter { $0.startTime >= tailStart - 0.5 } }
            var voices: [SpeakerSpan]?
            if !segments.isEmpty {
                setStage("Telling speakers apart", for: activity)
                var found = transcribed.speakers
                // The local detector always runs: it gives the voice prints, and the labels too when the engine gave none.
                // Prints belong to its own spans, so those are what they are mapped through.
                do {
                    let local = try await SpeakerDiarizer.diarize(mediaURL)
                    spanPrints = local.prints
                    spanList = local.spans
                    if found == nil { found = local.spans }
                } catch { Self.log.error("local speaker detection failed: \(String(describing: error), privacy: .public)") }
                Self.log.info("speaker spans used: \(found?.count ?? -1)")
                if let spans = found, !spans.isEmpty {
                    voices = spans
                    segments = segments.droppingUnvoiced(spans)
                }
                setStage(nil, for: activity)
            }
            let newLines = segments, spans = voices, printOfSpan = spanPrints, localSpans = spanList ?? []
            let known = spanPrints.isEmpty ? [:] : VoicePrints.people(in: await allRecordings().filter { $0.id != recording.id })
            try await store.update(id: recording.id) { latest in
                // The import may have given the recording longer audio while this ran.
                let decision = TranscriptionPolicy.decide(
                    startedPath: recording.mediaRelativePath, startedAnchors: recording.clockAnchors,
                    latestPath: latest.mediaRelativePath, latestAnchors: latest.clockAnchors)
                if decision == .discard {
                    latest.transcribedThrough = nil
                    latest.processingState = .captured
                    return
                }
                // Voice prints per label, and names guessed from the voices of people named in other recordings.
                func prints(of lines: [TranscriptSegment]) -> [String: [Float]] {
                    lines.labels(for: localSpans).reduce(into: [:]) { result, pair in result[pair.value] = printOfSpan[pair.key] }
                }
                let transcript: MarkedTranscript
                if let tailStart {
                    transcript = latest.marked.adding(newLines, from: tailStart, spans: spans)
                } else {
                    let labelled = spans.map(newLines.assigningSpeakers) ?? newLines
                    // "Transcribe Again" starts clean. When the app does it by itself, the user's marks stay.
                    transcript = incremental ? latest.marked.replaced(by: labelled, prints: prints(of: labelled)) : MarkedTranscript(lines: labelled)
                }
                latest.setTranscript(transcript, heard: transcribed.language)
                latest.marked.recognise(prints: prints(of: latest.transcriptSegments), people: known)
                latest.englishSegments = [] // a translation of the old transcript no longer fits
                latest.transcribedThrough = audioSeconds
                // Only the part that was transcribed is done; the grown recording goes through the queue again.
                latest.processingState = decision == .save ? .ready : .captured
            }
            await reload()
        } catch let error as RecordingAccess.Denied {
            _ = try? await store.update(id: recording.id) {
                guard $0.processingState == .processing else { return }
                $0.processingState = $0.mediaRelativePath == recording.mediaRelativePath ? recording.processingState : .captured
                $0.skipTranscription = recording.skipTranscription
            }
            errorMessage = error.localizedDescription
            await reload()
        } catch {
            if (error as? LocalLibraryStoreError) != .recordingNotFound(recording.id) {
                _ = try? await store.update(id: recording.id) {
                    $0.processingState = TranscriptionPolicy.stateAfterFailure(startedPath: recording.mediaRelativePath, latestPath: $0.mediaRelativePath)
                }
                errorMessage = "Transcription failed"
            }
            await reload()
        }
    }

    /// Runs whisper.cpp on this Mac. With "Auto-detect" every part is written in the language spoken there, also in the new
    /// part of a recording that grew.
    private func transcribeLocally(
        job: LocalTranscriptionJob, recordingID: UUID, mediaURL: URL, tailStart: TimeInterval?, audioSeconds: TimeInterval?, activity: UUID
    ) async throws -> (segments: [TranscriptSegment], language: String?, speakers: [SpeakerSpan]?) {
        var configuredJob = LocalTranscriptionJob(
            executableURL: job.executableURL,
            audioURL: mediaURL,
            arguments: job.arguments.map { $0 == job.audioURL.path ? mediaURL.path : $0 },
            // A whole day of audio needs more than the usual limit: allow a quarter of its length, plus a margin.
            timeout: max(job.timeout, (audioSeconds ?? 0) / 4 + 300),
            maximumOutputBytes: job.maximumOutputBytes,
            expectsTimestampedJSON: job.expectsTimestampedJSON
        )
        configuredJob.spokenLanguages = job.spokenLanguages
        let finalJob = configuredJob, relay = ProgressRelay(self, activity: activity)
        let answers = languageAnswers[recordingID] ?? LanguageAnswers()
        languageAnswers[recordingID] = answers
        let work = Task.detached(priority: .utility) {
            try LocalTranscriptionEngine().transcribeByLanguage(finalJob, from: tailStart ?? 0, answers: answers, onProgress: { step in
                switch step {
                case .detecting(let value): relay.stage("Detecting the languages"); relay.report(value)
                case .transcribing(let value): relay.stage(nil); relay.report(value)
                }
            }, isCancelled: { Task.isCancelled })
        }
        let result = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
        languageAnswers[recordingID] = nil
        setStage(nil, for: activity)
        return (result.segments, result.language, nil)
    }

    /// Sends the audio to an online service (the user agreed to that in Settings). The same clean-up of invented
    /// text applies as for whisper.cpp output; speaker labels come with the answer when the service gives them.
    private func transcribeOnline(
        _ backend: any RemoteTranscriber, spokenLanguages: [String], mediaURL: URL, tailStart: TimeInterval?, activity: UUID
    ) async throws -> (segments: [TranscriptSegment], language: String?, speakers: [SpeakerSpan]?) {
        setStage("Uploading the audio", for: activity)
        let relay = ProgressRelay(self, activity: activity)
        // No language is given, so the service listens for it: the language of an earlier transcript would be forced on all speech.
        // The upload reports real progress. After it, the service works on the whole file and answers once, with
        // nothing to report until then, so the bar stays at 90% and the stage says what is going on.
        let result = try await backend.transcribe(wav: mediaURL, from: tailStart ?? 0, language: nil, progress: {
            relay.report($0)
            if $0 >= 0.89 { relay.stage("Waiting for the transcription service") }
        })
        Self.log.info("online transcription: \(result.segments.count) lines, \(result.speakers?.count ?? -1) speaker spans, \(Set((result.speakers ?? []).map(\.id)).count) voices, language \(result.language ?? "none", privacy: .public)")
        // The service names one language for all of it, so a line in the script of another language the user speaks is right too.
        let segments = result.segments.collapsingHallucinatedRepeats().droppingKnownHallucinations()
            .droppingWrongScriptGibberish(heard: result.language, spoken: spokenLanguages)
            .labelled(heard: result.language, spoken: spokenLanguages)
        setStage(nil, for: activity)
        return (segments, result.language, result.speakers)
    }

    /// Adds an English version of the transcript, translated by the summary provider. The original transcript is
    /// never changed. Sends the transcript text to that provider.
    func translateToEnglish(_ recording: LibraryRecording, backend: any SummaryBackend) async {
        guard let store, !recording.transcriptSegments.isEmpty else { return }
        errorMessage = nil
        let activity = begin(.translating, recording: recording.id)
        defer { end(activity) }
        let translator = TranscriptTranslator(backend: protectedBackend(backend, for: [recording]))
        let source = recording.transcriptSegments
        let ranges = TranscriptTranslator.chunks(of: source, maximumCharacters: min(6_000, backend.maximumInputCharacters / 2))
        var translations: [Int: String] = [:]
        do {
            for (index, range) in ranges.enumerated() {
                translations.merge(try await translator.translate(source, in: range, languages: recording.languages(of: source)).texts) { first, _ in first }
                setProgress(Double(index + 1) / Double(ranges.count), for: activity)
            }
            let result = TranscriptTranslator.assemble(original: source, translations: translations)
            try await store.applyGenerated(.translation, basedOn: recording) { $0.englishSegments = result.segments }
            if result.missing > 0 { errorMessage = "\(result.missing) line(s) came back untranslated and show in the original language" }
            await reload()
        } catch LocalLibraryStoreError.recordingNotFound {
            await reload()
        } catch is LocalLibraryStore.StaleResult {
            errorMessage = "This recording changed. Your edits were kept. Run the operation again for the latest version."
            await reload()
        } catch {
            errorMessage = "Translation failed"
        }
    }

    /// Writes the transcript out as clean, readable text with the summary provider and keeps it as a "clean text"
    /// artifact next to the summary. The transcript is not changed. Sends the transcript text to that provider.
    func writeCleanly(_ recording: LibraryRecording, backend: any SummaryBackend) async {
        guard let store, !recording.visibleSegments.isEmpty else { return }
        errorMessage = nil
        let activity = begin(.cleaning, recording: recording.id)
        defer { end(activity) }
        let transcript = MeetingSummarizer.transcriptText(recording.visibleSegments, names: recording.speakerNames) { recording.clockText(atOffset: $0, seconds: false) }
        do {
            let result = try await TranscriptCleaner(backend: protectedBackend(backend, for: [recording])).clean(
                transcript: transcript, languages: recording.languages, notes: recording.notes
            ) { done, total in self.setProgress(Double(done) / Double(total), for: activity) }
            guard !result.text.isEmpty else { errorMessage = "Writing cleanly returned nothing"; return }
            let artifact = LibraryGeneratedArtifact(kind: "clean text · \(result.disposition)", text: result.text)
            try await store.applyGenerated(.cleanText, basedOn: recording) { latest in
                latest.generatedArtifacts.removeAll { $0.kind.hasPrefix("clean text") }
                latest.generatedArtifacts.append(artifact)
            }
            await reload()
        } catch LocalLibraryStoreError.recordingNotFound {
            await reload()
        } catch is LocalLibraryStore.StaleResult {
            errorMessage = "This recording changed. Your edits were kept. Run the operation again for the latest version."
            await reload()
        } catch {
            errorMessage = "Writing cleanly failed"
        }
    }

    /// Replaces the text of the latest clean text with the user's own edit.
    func editCleanText(of id: UUID, text: String) async {
        guard let store else { return }
        do {
            try await store.update(id: id) { latest in
                if let index = latest.generatedArtifacts.lastIndex(where: { $0.kind.hasPrefix("clean text") }) {
                    latest.generatedArtifacts[index].text = text
                }
            }
            await reload()
        } catch {
            errorMessage = "Could not save the clean text"
        }
    }

    /// Hides or shows transcript lines. Hidden lines stay in the transcript but are left out of summaries and exports.
    func setHidden(_ segmentIDs: Set<UUID>, _ hidden: Bool, in id: UUID) async {
        guard let store else { return }
        do {
            try await store.update(id: id) { latest in
                if hidden { latest.hiddenSegmentIDs.formUnion(segmentIDs) } else { latest.hiddenSegmentIDs.subtract(segmentIDs) }
            }
            await reload()
        } catch {
            errorMessage = "Could not hide the lines"
        }
    }

    /// Removes transcript lines for good (and their English versions). The audio is not touched, and a summary
    /// already written stays until it is generated again.
    func deleteSegments(_ segmentIDs: Set<UUID>, in id: UUID) async {
        guard let store else { return }
        await phoneChanges?.noteOtherMacEdit(of: id)
        do {
            try await store.update(id: id) { latest in
                latest.transcriptSegments.removeAll { segmentIDs.contains($0.id) }
                latest.englishSegments.removeAll { segmentIDs.contains($0.id) }
                latest.hiddenSegmentIDs.subtract(segmentIDs)
            }
            await reload()
        } catch {
            errorMessage = "Could not delete the lines"
        }
    }

    /// Counts the lines of one detected voice as another's, for when the detector split one person in two.
    /// The name given to `from` moves over when `into` has none.
    func mergeSpeakers(of id: UUID, from: String, into: String) async {
        guard let store, from != into else { return }
        await phoneChanges?.noteOtherMacEdit(of: id)
        do {
            try await store.update(id: id) { latest in
                latest.speakersChangedAt = Date()
                for index in latest.transcriptSegments.indices where latest.transcriptSegments[index].speaker == from {
                    latest.transcriptSegments[index].speaker = into
                }
                if latest.speakerNames[into] == nil {
                    latest.speakerNames[into] = latest.speakerNames[from]
                    if latest.guessedSpeakerLabels.contains(from) { latest.guessedSpeakerLabels.insert(into) }
                }
                latest.speakerNames[from] = nil
                if latest.speakerPrints[into] == nil { latest.speakerPrints[into] = latest.speakerPrints[from] }
                latest.speakerPrints[from] = nil
                latest.guessedSpeakerLabels.remove(from)
            }
            await reload()
        } catch {
            errorMessage = "Could not merge the speakers"
        }
    }

    /// Names a diarized label ("Speaker 1") everywhere it shows. A blank name goes back to the label.
    func renameSpeaker(of id: UUID, label: String, to name: String) async {
        guard let store else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            try await store.update(id: id) { latest in
                if trimmed.isEmpty { latest.speakerNames[label] = nil } else { latest.speakerNames[label] = trimmed }
                latest.guessedSpeakerLabels.remove(label) // typing a name confirms it
            }
            await phoneChanges?.noteMacEdits([.speaker(label)], of: id)
            await reload()
        } catch {
            errorMessage = "Could not rename the speaker"
        }
    }

    /// Keeps a name guessed from a voice print; from now on it counts as confirmed and trains the print.
    func confirmSpeaker(of id: UUID, label: String) async {
        guard let store else { return }
        if (try? await store.update(id: id) { $0.guessedSpeakerLabels.remove(label) }) != nil {
            await phoneChanges?.noteMacEdits([.speaker(label)], of: id)
        }
        await reload()
    }

    /// Renames a person in every recording where they are named. A blank name clears it.
    func renamePerson(from old: String, to name: String) async {
        guard let store else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != old else { return }
        var renamed = false
        do {
            for recording in await allRecordings() where recording.speakerNames.values.contains(old) {
                try await store.update(id: recording.id) { latest in
                    for (label, current) in latest.speakerNames where current == old {
                        if trimmed.isEmpty { latest.speakerNames[label] = nil } else { latest.speakerNames[label] = trimmed }
                    }
                }
                let labels = recording.speakerNames.filter { $0.value == old }.keys
                await phoneChanges?.noteMacEdits(labels.map { .speaker($0) }, of: recording.id)
            }
            renamed = true
        } catch {
            errorMessage = "Could not rename the person in every recording. Try again."
        }
        // The mark follows only a rename that was saved. A rename that stopped part-way leaves it where it was.
        if renamed {
            var next = ownerProfile
            next.personRenamed(from: old, to: trimmed)
            if next != ownerProfile { saveOwnerProfile(next) }
        }
        await reload()
    }

    /// Marks `person` as the user. Another person who had the mark loses it: there is one mark.
    func markOwner(_ person: String) {
        var next = ownerProfile
        next.mark(person)
        saveOwnerProfile(next)
    }

    func clearOwner() {
        var next = ownerProfile
        next.clear()
        saveOwnerProfile(next)
    }

    /// Writes `owner.json`, and only then shows the new mark. A failed save keeps the old mark and says so.
    private func saveOwnerProfile(_ next: OwnerProfile) {
        do {
            try next.save(root: rootURL)
            ownerProfile = next
        } catch {
            errorMessage = "Could not save which person is you"
        }
    }

    private var isLearningVoices = false
    private var voiceLearningFailed = Set<UUID>()

    /// Runs by itself after the transcription queue and when the Speakers page opens. For recordings made before
    /// voice prints (or whose prints are missing): finds the voices again in recordings that have named speakers,
    /// and keeps a print for each label. Names and lines are not touched. One recording at a time; one that
    /// fails is not retried until the app restarts.
    func learnVoices() async {
        guard let store, !isLearningVoices else { return }
        isLearningVoices = true
        defer { isLearningVoices = false }
        for recording in await allRecordings() where recording.speakerPrints.isEmpty && !voiceLearningFailed.contains(recording.id) && !recording.speakerNames.isEmpty && !recording.transcriptSegments.isEmpty {
            guard let url = await mediaURL(for: recording), !url.hasDirectoryPath else { continue }
            let activity = begin(.learningVoices, recording: recording.id)
            defer { end(activity) }
            do {
                let (spans, spanPrints) = try await SpeakerDiarizer.diarize(url)
                let labelOf = recording.transcriptSegments.labels(for: spans)
                var prints: [String: [Float]] = [:]
                for (id, label) in labelOf { if let p = spanPrints[id] { prints[label] = p } }
                try await store.update(id: recording.id) { $0.speakerPrints = prints }
                if prints.isEmpty { voiceLearningFailed.insert(recording.id) } // nothing to keep: do not run it again every pass
            } catch {
                voiceLearningFailed.insert(recording.id)
                Self.log.error("learning voices failed: \(String(describing: error), privacy: .public)")
            }
        }
        await reload()
    }

    /// Replaces the text of the latest summary with the user's own wording, and marks it as edited so a
    /// regeneration can ask first. With no summary yet, the text becomes one.
    func editSummary(of id: UUID, text: String) async {
        guard let store else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            try await store.update(id: id) { latest in
                if let index = latest.generatedArtifacts.lastIndex(where: { $0.kind.hasPrefix("summary") }) {
                    latest.generatedArtifacts[index].text = trimmed
                    latest.generatedArtifacts[index].kind = LibraryGeneratedArtifact.editedSummaryKind
                } else {
                    latest.generatedArtifacts.append(LibraryGeneratedArtifact(kind: LibraryGeneratedArtifact.editedSummaryKind, text: trimmed))
                }
            }
            await reload()
        } catch {
            errorMessage = "Could not save the summary"
        }
    }

    /// Set from Settings. The Summarize button always works; only the automatic summary waits.
    var holdSummariesForSpeakerNames = true

    /// The summary that follows transcription. It waits while any speaker is still "Speaker N", because the
    /// summary uses their names for owners and decisions.
    private func summarizeAutomatically(_ recording: LibraryRecording, backend: any SummaryBackend) async {
        guard backend is AppleIntelligenceBackend || shareVisible(recording) else { return }
        if holdSummariesForSpeakerNames, recording.hasUnnamedSpeakers { return }
        // A clip of a few words has nothing to summarize: the model would invent a title and tasks. The Summarize
        // button still works for it.
        guard MeetingSummarizer.isWorthSummarizing(recording.visibleSegments) else { return }
        await generateSummary(recording, backend: backend)
    }

    /// Bytes on disk of what the pendant gave this Mac: the raw pages and the audio made from them.
    func pendantDataBytes() async -> Int64 {
        let folders = [vaultRootURL, rootURL.appendingPathComponent("PendantAudio", isDirectory: true)]
        return await Task.detached(priority: .utility) {
            folders.reduce(Int64(0)) { total, folder in
                let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.totalFileAllocatedSizeKey])
                return total + (files?.compactMap { ($0 as? URL)?.resolvingSymlinksInPath() }
                    .reduce(Int64(0)) { $0 + Int64((try? $1.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?.totalFileAllocatedSize ?? 0) } ?? 0)
            }
        }.value
    }

    func generateSummary(_ recording: LibraryRecording, backend: any SummaryBackend) async {
        guard let store else { return }
        let transcript = MeetingSummarizer.transcriptText(recording.visibleSegments, names: recording.speakerNames) { recording.clockText(atOffset: $0, seconds: false) }
        guard !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            errorMessage = "Transcribe this recording before generating a summary"
            return
        }
        let activity = begin(.summarizing, recording: recording.id)
        defer { end(activity) }
        do {
            let (parsed, disposition) = try await MeetingSummarizer(backend: protectedBackend(backend, for: [recording])).summarize(transcript: transcript, languages: recording.languages, notes: recording.notes, recordedOn: recording.startedAt)
            let artifact = LibraryGeneratedArtifact(kind: "summary · \(disposition)", text: parsed.summary)
            var given: String?
            let saved = try await store.applyGenerated(.summary, basedOn: recording) { latest in
                latest.generatedArtifacts.append(artifact)
                latest.decisions = parsed.decisions
                latest.openQuestions = parsed.openQuestions
                latest.actionItems = latest.actionItems.resummarized(with: parsed.actionItems.map { item in
                    ActionItem(text: item.text, owner: item.owner, recordingID: latest.id,
                               sourceSegmentID: latest.segmentID(atClock: item.at))
                })
                if let title = parsed.title, latest.hasGeneratedTitle {
                    latest.title = String(title.prefix(80))
                    given = latest.title
                }
            }
            if let given { await phoneChanges?.noteGeneratedTitle(given, of: saved.id) }
            await reload()
        } catch is LocalLibraryStore.StaleResult {
            errorMessage = "This recording changed. Your edits were kept. Run the operation again for the latest version."
            await reload()
        } catch {
            // A recording deleted while the summary was running needs no error.
            if (error as? LocalLibraryStoreError) != .recordingNotFound(recording.id) {
                errorMessage = "Summary generation failed"
            }
            await reload()
        }
    }

    /// Transcribes (and optionally summarizes) every `.captured` recording serially,
    /// so a sync that imports several encounters doesn't spawn N concurrent whisper
    /// processes. Safe to call repeatedly: `transcribe(_:job:)` moves a record out of
    /// `.captured` before this loop would revisit it, and a second concurrent call is
    /// blocked by `isProcessingQueue`.
    /// Puts recordings whose transcription failed back in the queue, for when the cause was setup (whisper or the
    /// model was missing) and has been fixed. Recordings that fail again are marked failed again, once per call.
    func retryFailedTranscriptions() async {
        guard let store else { return }
        let ids = recordings.filter { $0.processingState == .failed && $0.mediaRelativePath != nil }.map(\.id)
        do { try await store.requeue(.failed, candidates: ids) }
        catch { errorMessage = "Could not queue failed transcriptions." }
        await reload()
    }

    func processPendingTranscriptions(job: TranscriptionChoice?, summaryBackend: (any SummaryBackend)?) async {
        guard let job, !isProcessingQueue, !isCuttingConversations else { return }
        isProcessingQueue = true
        transcriptionQueueTotal = recordings.count {
            $0.processingState == .captured && TranscriptionPolicy.eligible($0, allowingPrivate: job.allowsPrivate, hiddenIDs: hiddenIDs)
        }
        transcriptionQueueCompleted = 0
        defer { isProcessingQueue = false; transcriptionQueueTotal = nil }

        // A sync can import a recording while the last steps below run. It would start this queue, be refused
        // because it is still running, and the recording would wait for the next sync. So look again after those
        // steps, with no await between that check and the flag being cleared.
        // Each recording is tried once for each audio file in one run, so a result that cannot be saved cannot make
        // the queue pick it again for ever. What is still waiting then is taken by the next run.
        var tried: Set<TranscriptionPolicy.Attempt> = []
        repeat {
            while !isCuttingConversations, let next = TranscriptionPolicy.next(in: recordings, tried: tried, allowingPrivate: job.allowsPrivate, hiddenIDs: hiddenIDs) {
                tried.insert(.init(next))
                await transcribe(next, job: job, incremental: true)
                if let summaryBackend, let updated = recordings.first(where: { $0.id == next.id }), updated.processingState == .ready {
                    await summarizeAutomatically(updated, backend: summaryBackend)
                }
                transcriptionQueueCompleted += 1
            }
            await learnVoices()
            await prunePendantAudio()
        } while !isCuttingConversations && TranscriptionPolicy.next(in: recordings, tried: tried, allowingPrivate: job.allowsPrivate, hiddenIDs: hiddenIDs) != nil
    }

    /// Re-transcribes every recording with local media, regardless of its
    /// current `processingState` — unlike `processPendingTranscriptions`,
    /// which only picks up `.captured` ones. For rerunning the whole library
    /// against a new model/language setting (e.g. the English-only-to-multilingual
    /// model swap). Serial for the same reason as the queue above: one whisper
    /// process at a time. Blocked by the same `isProcessingQueue` flag so it
    /// can't run concurrently with the auto-transcribe queue.
    func retranscribeAll(job: TranscriptionChoice?, summaryBackend: (any SummaryBackend)?) async {
        guard let job, !isProcessingQueue else { return }
        isProcessingQueue = true
        let targets = recordings.filter { TranscriptionPolicy.eligible($0, allowingPrivate: job.allowsPrivate, hiddenIDs: hiddenIDs) }
        transcriptionQueueTotal = targets.count
        transcriptionQueueCompleted = 0
        defer { isProcessingQueue = false; transcriptionQueueTotal = nil }

        for recording in targets {
            await transcribe(recording, job: job)
            if let summaryBackend, let updated = recordings.first(where: { $0.id == recording.id }), updated.processingState == .ready {
                await summarizeAutomatically(updated, backend: summaryBackend)
            }
            transcriptionQueueCompleted += 1
        }
    }

    /// Applies `change` to the action items of the recording that owns `item`, then saves it.
    private func updateActionItems(owning item: ActionItem, _ change: (inout [ActionItem]) -> Void) async {
        guard let recordingID = item.recordingID else { return }
        await update(recordingID, failure: "Could not save the recording") { change(&$0.actionItems) }
    }

    func toggle(_ item: ActionItem) async {
        await updateActionItems(owning: item) { items in
            guard let index = items.firstIndex(where: { $0.id == item.id }) else { return }
            items[index].state = item.state == .completed ? .open : .completed
        }
    }

    func editActionItem(_ item: ActionItem, text: String) async {
        await updateActionItems(owning: item) { items in
            guard let index = items.firstIndex(where: { $0.id == item.id }) else { return }
            items[index].edit(text: text)
        }
    }

    func addToReminders(_ item: ActionItem) async throws {
        guard let row = recordings.first(where: { $0.id == item.recordingID }) else { throw RecordingAccess.Denied.recording }
        try access.require([row])
        try await Reminders.add(item, from: row) { try access.require([row]) }
        await updateActionItems(owning: item) { items in
            guard let index = items.firstIndex(where: { $0.id == item.id }) else { return }
            items[index].markSentToReminders()
        }
    }

    func deleteActionItem(_ item: ActionItem) async {
        await updateActionItems(owning: item) { $0.removeAll { $0.id == item.id } }
    }

    func clearCompletedActionItems() async {
        for recording in recordings where recording.actionItems.contains(where: { $0.state == .completed }) {
            await update(recording.id, failure: "Could not save the recording") {
                $0.actionItems.removeAll { $0.state == .completed }
            }
        }
    }

    /// Pendant clocks read ~0 for pages recorded before the device was ever paired/synced.
    /// Treat anything before 2020 as an unset clock rather than showing a decades-old date.
    /// Pendant recordings imported before page times were kept get them now, from the pages still in the vault.
    /// Recordings whose pages are gone keep using `startedAt + offset`.
    func backfillClockAnchors(encounterGapMilliseconds: UInt64) async {
        guard let store, !isBackfillingClock else { return }
        let wanted = recordings.filter { $0.pendantEncounterKey != nil && $0.clockAnchors.isEmpty && $0.mediaRelativePath != nil }
        guard !wanted.isEmpty else { return }
        isBackfillingClock = true
        defer { isBackfillingClock = false }
        let pages = await libraryPages(encounterGapMilliseconds: encounterGapMilliseconds)
        let keys = wanted.map { ($0.id, $0.pendantEncounterKey!) }
        let found = await Task.detached(priority: .utility) { () -> [UUID: [ClockAnchor]] in
            guard let pipeline = try? pages.pipeline() else { return [:] }
            let encounters = pipeline.allEncounterPageOffsets()
            var result: [UUID: [ClockAnchor]] = [:]
            for (id, key) in keys {
                guard let encounter = encounters.first(where: { $0.pageKeys.contains(key) }) else { continue }
                let anchors = Self.clockAnchors(from: encounter.offsets)
                if !anchors.isEmpty { result[id] = anchors }
            }
            return result
        }.value
        for (id, anchors) in found {
            _ = try? await store.update(id: id) { if $0.clockAnchors.isEmpty { $0.clockAnchors = anchors } }
        }
        if !found.isEmpty { await reload() }
    }

    /// One anchor per page that has a believable timestamp.
    nonisolated static func clockAnchors(from offsets: [PendantPageAudioOffset]) -> [ClockAnchor] {
        offsets.compactMap { page in
            page.timestampMilliseconds.flatMap(plausibleDate(fromMilliseconds:)).map { ClockAnchor(audioOffset: page.startSeconds, wallTime: $0) }
        }
    }

    nonisolated private static func plausibleStart(of session: PendantLibraryExportedSession) -> Date? {
        session.earliestTimestampMilliseconds.flatMap(plausibleDate(fromMilliseconds:))
    }

    nonisolated private static func plausibleDate(fromMilliseconds ms: UInt64) -> Date? {
        let date = Date(timeIntervalSince1970: Double(ms) / 1_000)
        return date > Date(timeIntervalSince1970: 1_577_836_800) ? date : nil
    }

    private func captureTitle(for request: MacAudioCaptureRequest) -> String {
        switch request.source {
        case .systemAudio: "Mac audio capture"
        case .application(let application): "\(application.name) capture"
        }
    }
}

// MARK: - Cutting the day into conversations

/// One requested cut: where in the transcript the new conversation starts, and an optional title for it.
struct ConversationCutRequest: Equatable {
    let time: TimeInterval
    let title: String?
    /// The piece before this cut, or the one after it, is left out of transcription (when it has no transcript yet).
    var skipBefore = false
    var skipAfter = false
}

extension LibraryController {
    private var boundariesURL: URL { rootURL.appendingPathComponent("conversation-boundaries.json") }

    /// Cuts a stretch out of a recording as its own conversation, exactly as `plan` says. What lies before and after it
    /// is left as separate recordings that are not transcribed (unless the recording already has a transcript, which is
    /// then divided as usual). Needs no transcript.
    func cutRange(
        of recording: LibraryRecording, plan: StretchPlan, title: String?,
        encounterGapMilliseconds: UInt64, job: TranscriptionChoice?, summaryBackend: (any SummaryBackend)?
    ) async -> Bool {
        errorMessage = nil
        if let problem = StretchOutcome.plan(plan).problem(for: .cut) { errorMessage = problem; return false }
        let clean = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = (clean?.isEmpty ?? true) ? nil : clean
        var requests: [ConversationCutRequest] = []
        if let time = plan.cutStart { requests.append(ConversationCutRequest(time: time, title: name, skipBefore: true)) }
        if let time = plan.cutEnd { requests.append(ConversationCutRequest(time: time, title: nil, skipAfter: true)) }
        // Up to the end that the user saw: what the Pendant has added since stays a recording of its own.
        let done = await splitPieces(recording, at: requests, plan: plan, atEnd: plan.cutEnd == nil, encounterGapMilliseconds: encounterGapMilliseconds, job: job, summaryBackend: summaryBackend) != nil
        // With no cut at the start, the conversation is the original recording: it takes the name itself.
        if done, plan.cutStart == nil, let name { _ = try? await store?.update(id: recording.id) { $0.title = name }; await reload() }
        return done
    }

    /// What the plan for a stretch is made from, for each of these recordings. The action reads the same again, so it can
    /// see that the plan is still true.
    func stretchAudio(of recordings: [LibraryRecording], encounterGapMilliseconds: UInt64) async -> [UUID: StretchAudio] {
        var result: [UUID: StretchAudio] = [:]
        var fromPendant: [LibraryRecording] = []
        for recording in recordings {
            if case .pendant = recording.source { fromPendant.append(recording) } else { result[recording.id] = await captureAudio(of: recording) }
        }
        guard !fromPendant.isEmpty else { return result }
        // Only to show: the action reads again, and checks the files of the pages too.
        var pages = await libraryPages(encounterGapMilliseconds: encounterGapMilliseconds)
        pages.checksOldFiles = false
        let vault = pages, wanted = fromPendant
        let found = await Task.detached(priority: .utility) { (try? vault.pipeline().stillShown(of: wanted)) ?? wanted.map { _ in nil } }.value
        for (recording, audio) in zip(wanted, found) {
            result[recording.id] = audio?.stretch ?? StretchAudio(seconds: 0, problem: ShownAudio.pagesProblem)
        }
        return result
    }

    private func captureAudio(of recording: LibraryRecording) async -> StretchAudio {
        guard let url = await mediaURL(for: recording), let seconds = AudioFiles.seconds(of: url) else {
            return StretchAudio(seconds: 0, problem: "Could not read this recording's audio")
        }
        return StretchAudio(seconds: seconds)
    }

    /// A cut and the delete of a stretch work only on the pages that the recording showed. This imports first, with the
    /// settings as they are now. It gives the recording as it is saved after that, and what the user saw of it: the
    /// recording may have grown at its end. Nil, with the reason in `errorMessage`, after any other change. `audio` is
    /// nil for a Mac capture. `current` is the audio that the saved recording has.
    private func stillShown(
        _ shown: LibraryRecording, encounterGapMilliseconds: UInt64
    ) async -> (now: LibraryRecording, audio: ShownAudio?, current: ShownAudio?)? {
        guard case .pendant(let deviceName) = shown.source else {
            let now = await store?.recordings() ?? []
            if let problem = ShownAudio.problem(shown: [shown], now: now) { errorMessage = problem; return nil }
            return now.first { $0.id == shown.id }.map { ($0, nil, nil) }
        }
        await syncPendant(deviceName: deviceName, encounterGapMilliseconds: encounterGapMilliseconds)
        let pages = await libraryPages(encounterGapMilliseconds: encounterGapMilliseconds)
        guard let now = pages.library.first(where: { $0.id == shown.id }) else { errorMessage = ShownAudio.changedProblem; return nil }
        if holdsNoAudioOfItsOwn(now) { errorMessage = Self.mergedAwayMessage; return nil }
        let found = await Task.detached(priority: .utility) { (try? pages.pipeline().stillShown(of: [shown, now])) ?? [nil, nil] }.value
        guard let audio = found[0] else {
            errorMessage = now.mediaRelativePath == shown.mediaRelativePath ? ShownAudio.pagesProblem : ShownAudio.changedProblem
            return nil
        }
        return (now, audio, found[1])
    }

    /// A merge needs recordings that did not change at all. This imports first, like `stillShown`.
    private func unchanged(_ shown: [LibraryRecording], encounterGapMilliseconds: UInt64) async -> [LibraryRecording]? {
        if case .pendant(let deviceName)? = shown.first?.source {
            await syncPendant(deviceName: deviceName, encounterGapMilliseconds: encounterGapMilliseconds)
        }
        let pages = await libraryPages(encounterGapMilliseconds: encounterGapMilliseconds)
        let now = pages.library
        if ShownAudio.problem(shown: shown, now: now) != nil {
            let audio = await Task.detached(priority: .utility) { (try? pages.pipeline().stillShown(of: shown)) ?? [] }.value
            errorMessage = ShownAudio.mergeProblem(shown: shown, now: now, audio: audio)
            return nil
        }
        return shown.compactMap { old in now.first { $0.id == old.id } }
    }

    /// The queue does not start while a cut or a merge runs. After a refusal, start what waited. This does not wait for
    /// it, so the reason of the refusal is shown at once.
    private func restartQueue(job: TranscriptionChoice?, summaryBackend: (any SummaryBackend)?) {
        guard let job, TranscriptionPolicy.next(in: recordings, tried: [], allowingPrivate: job.allowsPrivate, hiddenIDs: hiddenIDs) != nil else { return }
        Task { await processPendingTranscriptions(job: job, summaryBackend: summaryBackend) }
    }

    /// Deletes a stretch from a recording: cuts around it, then deletes the piece in the middle. What is left on either
    /// side stays as its own recording. `plan` is what the user confirmed. If it is not true any more, nothing changes.
    func deleteRange(
        of recording: LibraryRecording, plan: StretchPlan,
        encounterGapMilliseconds: UInt64, job: TranscriptionChoice?, summaryBackend: (any SummaryBackend)?
    ) async -> Bool {
        errorMessage = nil
        guard !isCuttingConversations else { errorMessage = "Wait until the other cut or merge is finished"; return false }
        if let blocker = recording.cutBlocker { errorMessage = blocker; return false }
        var finished = false
        defer { if !finished { restartQueue(job: job, summaryBackend: summaryBackend) } }
        let activity = begin(.deleting, recording: recording.id)
        let found = await stillShown(recording, encounterGapMilliseconds: encounterGapMilliseconds)
        self.end(activity)
        guard let (saved, audio, _) = found else { return false }
        // The times are those of the audio that the user saw.
        let now: StretchAudio
        if let audio { now = audio.stretch } else { now = await captureAudio(of: recording) }
        guard plan.isTrue(of: recording, audio: now) else { errorMessage = now.problem ?? StretchPlan.changedProblem; return false }
        guard plan.takesTheLines(of: recording, in: saved, grownAt: audio?.grownAt) else { errorMessage = CutTextError.linesProblem; return false }
        let requests = plan.cutTimes.map { ConversationCutRequest(time: $0, title: nil) }
        // The pages of the chosen time, from what the user saw. Only these may be deleted.
        var chosen: [PendantPageIdentity]?
        if let audio {
            chosen = audio.pages(from: plan.cutStart, to: plan.cutEnd)
            guard chosen != nil else { errorMessage = audio.stretchProblem(from: plan.cutStart, to: plan.cutEnd); return false }
        }
        // A recording that has grown is never deleted whole: the new pages are cut off first.
        guard !requests.isEmpty || audio?.newPages.isEmpty == false else {
            return await delete([recording.id], part: .recording, expecting: chosen, encounterGapMilliseconds: encounterGapMilliseconds).done.count == 1
        }
        // Nothing is transcribed yet: the middle piece is about to go, and the rest is done once it has.
        guard let pieces = await splitPieces(recording, at: requests, plan: plan, atEnd: plan.cutEnd == nil, deletesPiece: true, encounterGapMilliseconds: encounterGapMilliseconds, job: nil, summaryBackend: nil) else { return false }
        // One more piece when there are new pages at the end.
        guard pieces.count > requests.count else {
            errorMessage = "The recording was not cut as expected, so nothing was deleted."
            return false
        }
        let middle = plan.cutStart == nil ? pieces[0] : pieces[1]
        let deleted = await delete([middle], part: .recording, expecting: chosen, encounterGapMilliseconds: encounterGapMilliseconds).done.count == 1
        let problem = errorMessage
        finished = true
        await finishCutting(ids: pieces.filter { $0 != middle || !deleted }, job: job, summaryBackend: summaryBackend)
        if !deleted { errorMessage = "The stretch is a recording of its own now, but it was not deleted. \(problem.map { $0 + " " } ?? "")You can delete that recording from the Library." }
        return deleted
    }

    /// Why a recording cannot be cut (or have a stretch deleted), or nil if it can. A pendant recording is cut at the
    /// pendant's pages; a Mac capture is cut out of its audio file.
    func cutBlocker(for recording: LibraryRecording) -> String? { recording.cutBlocker }

    /// Why a recording cannot be merged, or nil if it can. Joining works on the pendant's pages, so only pendant recordings.
    func conversationEditBlocker(for recording: LibraryRecording) -> String? {
        guard case .pendant = recording.source else { return "Only pendant recordings can be merged." }
        guard recording.mediaRelativePath != nil else { return "The audio was deleted, so this recording can't be merged." }
        return nil
    }

    /// Starts new conversations at the given times. The cut is stored against the pendant's own pages and applied
    /// whenever pages are assembled, so later syncs keep it; the transcript is divided, not redone.
    @discardableResult
    func splitPendantRecording(
        _ recording: LibraryRecording,
        at requests: [ConversationCutRequest],
        encounterGapMilliseconds: UInt64,
        job: TranscriptionChoice?,
        summaryBackend: (any SummaryBackend)?
    ) async -> Bool {
        await splitPieces(recording, at: requests, encounterGapMilliseconds: encounterGapMilliseconds, job: job, summaryBackend: summaryBackend) != nil
    }

    /// The pieces the recording became, in time order (the first is the recording itself), or nil when nothing was cut.
    /// `recording` is what the user saw, and the times are in its audio. With `atEnd`, pages that arrived since then
    /// become a piece of their own. With `plan`, it cuts exactly as that says, or not at all.
    /// With `deletesPiece`, one of the pieces is deleted next. Then the notes and tasks first move out of it, and the
    /// answer is also nil when the text could not be saved with the pieces.
    private func splitPieces(
        _ recording: LibraryRecording,
        at requests: [ConversationCutRequest],
        plan: StretchPlan? = nil,
        atEnd: Bool = false,
        deletesPiece: Bool = false,
        encounterGapMilliseconds: UInt64,
        job: TranscriptionChoice?,
        summaryBackend: (any SummaryBackend)?
    ) async -> [UUID]? {
        await waitForPageWork(alsoCutting: false)
        guard !isCuttingConversations else { errorMessage = "Wait until the other cut or merge is finished"; return nil }
        errorMessage = nil
        guard let store, !requests.isEmpty || atEnd, recordings.contains(where: { $0.id == recording.id }) else { return nil }
        if let blocker = cutBlocker(for: recording) { errorMessage = blocker; return nil }
        guard transcribingID != recording.id else { errorMessage = StretchOutcome.transcribingProblem; return nil }
        guard let token = cutting.begin() else { return nil }
        var finished = false
        defer {
            cutting.end(token)
            if !finished { restartQueue(job: job, summaryBackend: summaryBackend) }
        }
        let activity = begin(.cutting, recording: recording.id)
        defer { end(activity) }
        let shown = recording
        guard let (recording, seen, saved) = await stillShown(shown, encounterGapMilliseconds: encounterGapMilliseconds) else { return nil }
        guard transcribingID != recording.id else { errorMessage = StretchOutcome.transcribingProblem; return nil }
        // From here to the write below nothing is transcribed, so this is looked at before the sound is cut.
        if deletesPiece, let plan, !plan.takesTheLines(of: shown, in: recording, grownAt: seen?.grownAt) { errorMessage = CutTextError.linesProblem; return nil }
        let hadTranscript = recording.processingState == .ready
        // How far the saved audio is transcribed. A recording that has grown waits for its new part only.
        let through = hadTranscript ? saved?.seconds ?? recording.transcribedThrough : recording.transcribedThrough

        // Make the pieces: the pendant's are found again from its pages, a Mac capture's are cut out of its audio file.
        // Either way: the recording and the new ones in time order, and where each cut fell in the audio.
        let ids: [UUID], cuts: [(request: ConversationCutRequest, offset: TimeInterval)]
        var transcripts: [ShownAudio.PieceTranscript]?
        if case .pendant = recording.source {
            guard let made = await cutPendantPieces(shown, at: requests, plan: plan, atEnd: atEnd, deletesPiece: deletesPiece, through: through, encounterGapMilliseconds: encounterGapMilliseconds) else { return nil }
            (ids, cuts, transcripts) = (made.ids, made.cuts, made.transcripts)
        } else {
            guard let made = await cutCapturePieces(recording, at: requests, plan: plan) else { return nil }
            (ids, cuts) = made
        }

        let changedAt = Date() // every piece has new audio or a divided transcript: the text export waits for it to settle
        func update(_ latest: inout LibraryRecording, _ index: Int, from whole: LibraryRecording) {
            latest.audioChangedAt = changedAt
            if let transcript = transcripts?[index] {
                latest.transcribedThrough = transcript.through
                if transcript.isComplete { latest.processingState = .ready } else if latest.processingState == .ready { latest.processingState = .captured }
            } else if hadTranscript { latest.processingState = .ready }
            // A part the user cut away from a conversation is not transcribed unless they ask for it.
            let skipped = (index < cuts.count && cuts[index].request.skipBefore)
                || (index > 0 && cuts[index - 1].request.skipAfter)
            if skipped && !hadTranscript && through == nil { latest.skipTranscription = true }
            // A summary of the whole recording says nothing true about a part of it.
            latest.generatedArtifacts = []
            if requests.isEmpty, index == 0 { latest.keepSummary(of: shown, from: whole) }
            if index > 0, let title = cuts[index - 1].request.title { latest.title = title }
        }
        do {
            // In one write, so no line and no note can be lost or be in two parts. The text is the one that is saved
            // now: the user may have hidden or named something since.
            try await store.update(ids: ids) { latest in
                let whole = latest[0]
                try latest.divideText(cutAt: cuts.map { TranscriptCut(time: $0.request.time, audioOffset: $0.offset) },
                                      deleting: deletesPiece ? plan : nil, shown: shown)
                for index in latest.indices { update(&latest[index], index, from: whole) }
            }
        } catch {
            await reload()
            let changed = error as? CutTextError == .linesChanged
            errorMessage = CutTextError.partsProblem(deleting: deletesPiece, then: changed ? "The transcript was changed during the cut." : nil)
            if deletesPiece { return nil }
        }
        await reload()
        finished = true
        await finishCutting(ids: ids, token: token, job: job, summaryBackend: summaryBackend)
        return ids
    }

    /// The cut is stored against the pendant's own pages and applied whenever pages are assembled; a sync then
    /// creates the new recordings. Cutting never goes into the chosen line: the audio starts at the page boundary at
    /// or just before the time. `recording` is what the user saw. `through` is how far its audio is transcribed now.
    private func cutPendantPieces(
        _ recording: LibraryRecording, at requests: [ConversationCutRequest], plan: StretchPlan?, atEnd: Bool, deletesPiece: Bool, through: TimeInterval?, encounterGapMilliseconds: UInt64
    ) async -> (ids: [UUID], cuts: [(request: ConversationCutRequest, offset: TimeInterval)], transcripts: [ShownAudio.PieceTranscript])? {
        let pages = await libraryPages(encounterGapMilliseconds: encounterGapMilliseconds)
        guard let shown = await Task.detached(priority: .utility, operation: { try? pages.pipeline().stillShown(of: [recording])[0] }).value else {
            errorMessage = ShownAudio.pagesProblem
            return nil
        }
        if let plan, !plan.isTrue(of: recording, audio: shown.stretch) { errorMessage = StretchPlan.changedProblem; return nil }
        let allCuts = shown.cuts(at: requests.map(\.time), atEnd: atEnd)
        guard !allCuts.isEmpty else { errorMessage = "Nothing to cut there. A cut falls between two Pendant pages (about 1.5 seconds each)."; return nil }

        // Looked at before anything is stored: each cut must give its own recording.
        let works = await Task.detached(priority: .utility) { (try? pages.wouldCut(shown, at: allCuts)) ?? false }.value
        guard works, plan == nil || allCuts.filter({ $0.index < requests.count }).count == requests.count else { errorMessage = ShownAudio.changedProblem; return nil }

        var stored = pages.boundaries
        do { try stored.split(at: allCuts.map(\.pageKey)) } catch { errorMessage = "Could not save the cut"; return nil }
        guard case .pendant(let deviceName) = recording.source else { return nil }
        await syncPendant(deviceName: deviceName, encounterGapMilliseconds: encounterGapMilliseconds)

        // The first piece is the recording we cut; each later piece was created from the page it starts at. New pages
        // without sound are no recording yet.
        func piece(_ cut: ShownAudio.Cut) -> LibraryRecording? { recordings.first { $0.pendantEncounterKey == cut.pageKey } }
        let cuts = allCuts.filter { $0.hasSound || piece($0) != nil }
        let later = cuts.compactMap(piece)
        guard later.count == cuts.count else {
            // The import did nothing at all: take the cut back, so nothing has changed. Not while another import runs,
            // because that one can have read the cut already.
            let same = recordings.contains { $0.id == recording.id && $0.mediaRelativePath == recording.mediaRelativePath }
            if later.isEmpty, same, !isChangingPages, (try? stored.restore(pages.boundaries)) != nil {
                errorMessage = "The recording could not be cut. Nothing was changed."
                return nil
            }
            errorMessage = CutTextError.partsProblem(deleting: deletesPiece, then: "Some new recordings were not created. Sync again to finish.")
            return nil
        }
        let all = recordings.filter { $0.id == recording.id } + later
        let after = await libraryPages(encounterGapMilliseconds: encounterGapMilliseconds)
        let audio = await Task.detached(priority: .utility) { (try? after.pipeline().stillShown(of: all)) ?? all.map { _ in nil } }.value
        return ([recording.id] + later.map(\.id), cuts.map { cut in
            (cut.index < requests.count ? requests[cut.index] : ConversationCutRequest(time: cut.startSeconds, title: nil), cut.startSeconds)
        }, shown.transcripts(after: allCuts, through: through, pieces: audio))
    }

    /// Cuts a Mac capture's audio at the requested times. Each piece is written to a new folder of its own (so deleting
    /// one never touches another), the recording takes the first piece's file and a new recording is made for each later
    /// piece. Only then is the old capture folder, with its raw segments, removed. If anything fails, the original is
    /// left as it was.
    private func cutCapturePieces(
        _ recording: LibraryRecording, at requests: [ConversationCutRequest], plan: StretchPlan?
    ) async -> (ids: [UUID], cuts: [(request: ConversationCutRequest, offset: TimeInterval)])? {
        guard let store, let source = await mediaURL(for: recording), let seconds = AudioFiles.seconds(of: source) else {
            errorMessage = "Could not read this recording's audio"
            return nil
        }
        if let plan, !plan.isTrue(of: recording, audio: StretchAudio(seconds: seconds)) { errorMessage = StretchPlan.changedProblem; return nil }
        // A plan has every cut in order, with a piece between them. Of other cuts, those too close to an end or to each
        // other are left out.
        let places = plan == nil ? captureCuts(at: requests.map(\.time), seconds: seconds) : Array(requests.indices)
        let cuts = places.map { (request: requests[$0], offset: requests[$0].time) }
        guard !cuts.isEmpty else { errorMessage = "Nothing to cut there"; return nil }

        let edges = [0] + cuts.map(\.offset) + [seconds]
        let captureRoot = rootURL.appendingPathComponent("MacCapture", isDirectory: true)
        let folders = edges.dropLast().map { _ in captureRoot.appendingPathComponent(UUID().uuidString, isDirectory: true) }
        var created: [UUID] = []
        do {
            for (index, folder) in folders.enumerated() {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try await AudioFiles.exportRange(of: source, from: edges[index], to: edges[index + 1], destination: folder.appendingPathComponent("recording.m4a"))
            }
            // The new recordings first: if one cannot be saved, the original has not been touched.
            for index in 1..<folders.count {
                let piece = LibraryRecording(
                    title: "\(recording.title) (\(index + 1))", source: recording.source,
                    mediaRelativePath: "MacCapture/\(folders[index].lastPathComponent)/recording.m4a",
                    startedAt: recording.startedAt.addingTimeInterval(edges[index]),
                    endedAt: recording.startedAt.addingTimeInterval(edges[index + 1])
                )
                try await store.create(piece, privateWith: [recording.id])
                created.append(piece.id)
            }
            try await store.update(id: recording.id) { latest in
                latest.mediaRelativePath = "MacCapture/\(folders[0].lastPathComponent)/recording.m4a"
                latest.endedAt = recording.startedAt.addingTimeInterval(edges[1])
            }
        } catch {
            for id in created { try? await store.delete(id: id) }
            for folder in folders { try? FileManager.default.removeItem(at: folder) }
            errorMessage = "Could not cut the audio"
            await reload()
            return nil
        }
        let oldFolder = source.deletingLastPathComponent()
        if oldFolder.deletingLastPathComponent().lastPathComponent == "MacCapture" { try? FileManager.default.removeItem(at: oldFolder) }
        return ([recording.id] + created, cuts)
    }

    private static let mergedAwayMessage = "The audio of this recording is already part of an earlier recording. Cut or merge that one. If you do not need this one, delete it: the audio stays in the earlier recording."

    /// Left over from a merge: the pages of this recording are now in another recording of the library, so a cut or a
    /// merge would work on that recording's audio.
    private func holdsNoAudioOfItsOwn(_ recording: LibraryRecording) -> Bool {
        let others = Set(recordings.map(\.id))
        return MergedRecordings.isMergedAway(recording, entries: ((try? MergedRecordings(root: rootURL).entries) ?? []).filter { others.contains($0.into) })
    }

    /// Joins pendant recordings that follow each other into one. The recordings must be next to each other in time.
    @discardableResult
    func mergePendantRecordings(
        ids: Set<UUID>,
        encounterGapMilliseconds: UInt64,
        job: TranscriptionChoice?,
        summaryBackend: (any SummaryBackend)?
    ) async -> Bool {
        await waitForPageWork(alsoCutting: false)
        guard !isCuttingConversations else { errorMessage = "Wait until the other cut or merge is finished"; return false }
        errorMessage = nil
        guard let store else { return false }
        var chosen = recordings.filter { ids.contains($0.id) }.sorted { $0.startedAt < $1.startedAt }
        guard chosen.count >= 2, let first = chosen.first, let last = chosen.last else { return false }
        for recording in chosen {
            if let blocker = conversationEditBlocker(for: recording) { errorMessage = blocker; return false }
            if transcribingID == recording.id { errorMessage = StretchOutcome.transcribingProblem; return false }
        }
        guard let token = cutting.begin() else { return false }
        var finished = false
        defer {
            cutting.end(token)
            if !finished { restartQueue(job: job, summaryBackend: summaryBackend) }
        }
        let activity = begin(.cutting, recording: first.id)
        defer { end(activity) }
        guard let now = await unchanged(chosen, encounterGapMilliseconds: encounterGapMilliseconds) else { return false }
        chosen = now
        let between = recordings.contains { other in
            if case .pendant = other.source, !ids.contains(other.id), other.startedAt > first.startedAt, other.startedAt < last.startedAt { return true }
            return false
        }
        guard !between else { errorMessage = "Only recordings that follow each other can be merged. Select the ones in between too."; return false }
        // Before anything changes: the merge notes need a readable file and a folder that can be written to.
        do { try MergedRecordings(root: rootURL).preflight() } catch {
            errorMessage = error.localizedDescription
            return false
        }
        if chosen.contains(where: holdsNoAudioOfItsOwn) { errorMessage = Self.mergedAwayMessage; return false }
        if chosen.contains(where: { $0.id == transcribingID }) { errorMessage = StretchOutcome.transcribingProblem; return false }
        if let problem = MergedRecordings.transcriptProblem(chosen) { errorMessage = problem; return false }

        // Each later recording is joined at the first page it starts with; look before changing anything.
        let pages = await libraryPages(encounterGapMilliseconds: encounterGapMilliseconds)
        let parts = chosen
        let plan = await Task.detached(priority: .utility) { (try? pages.joinPlan(for: parts)) ?? nil }.value
        guard let plan else {
            errorMessage = "Could not merge these: the stored Pendant pages are not exactly the audio of these recordings, or they do not follow each other. Nothing was changed."
            return false
        }

        var stored = pages.boundaries
        do { try stored.join(at: plan.pageKeys) } catch { errorMessage = "Could not save the merge"; return false }
        guard case .pendant(let deviceName) = first.source else { return false }
        await syncPendant(deviceName: deviceName, encounterGapMilliseconds: encounterGapMilliseconds)

        // The earliest recording took the joined audio. Give it everything the others had, then drop them.
        let allTranscribed = chosen.allSatisfy { $0.processingState == .ready }
        let after = await libraryPages(encounterGapMilliseconds: encounterGapMilliseconds)
        let fit = await Task.detached(priority: .utility) { () -> JoinedAudio in
            guard let joined = after.library.first(where: { $0.id == first.id }), let pipeline = try? after.pipeline() else { return .unknown }
            return pipeline.fit(of: joined, joining: parts)
        }.value
        // The marks as saved now: the user may have hidden or named something since.
        let transcript = MarkedTranscript.joined(zip(chosen, [0.0] + plan.offsets).map { old, offset in
            ((after.library.first { $0.id == old.id } ?? old).marked, offset)
        })
        let items = chosen.flatMap(\.actionItems).map { $0.moved(to: first.id) }
        let notes = chosen.map(\.notes).filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.joined(separator: "\n\n")
        // The rows as saved now: one can have become Private since.
        let tags = LibraryRecording.joinedTags(of: chosen + after.library.filter { ids.contains($0.id) && $0.isPrivate })
        let changedAt = Date()
        do {
            try await store.update(id: first.id) { latest in
                latest.audioChangedAt = changedAt // joined audio and text: the text export waits for it to settle
                latest.englishSegments = []
                latest.setTranscript(transcript, heard: nil)
                if allTranscribed {
                    switch fit {
                    case .same(let seconds): (latest.transcribedThrough, latest.processingState) = (seconds, .ready)
                    case .longer(let seconds): (latest.transcribedThrough, latest.processingState) = (seconds, .captured)
                    case .different: (latest.transcribedThrough, latest.processingState) = (nil, .captured)
                    case .unknown: (latest.transcribedThrough, latest.processingState) = (nil, .ready)
                    }
                }
                latest.generatedArtifacts = []
                latest.actionItems = items
                latest.notes = notes
                latest.setTags(tags)
            }
        } catch { errorMessage = "Could not update the merged recording"; return false }
        // Not `delete(_:)`: the pendant pages of the others now belong to the merged recording and must stay.
        // All merges are noted in one write, and only then are the recordings deleted. If the write fails, nothing is
        // deleted. A delete that fails leaves its recording out of the export, because its text is in `first`.
        do {
            let failed = try await MergedRecordings(root: rootURL).finishMerge(chosen.dropFirst().map(\.id), into: first.id, store: store)
            if !failed.isEmpty {
                errorMessage = "The recordings were joined, but \(failed.count) old recording(s) could not be removed. You can delete them by hand. The merged recording keeps the audio and the text."
            }
        } catch {
            lastImport = nil // the next sync imports again, and notes the old recordings as merged
            errorMessage = "The recordings were joined, but the merge could not be noted, so the old recordings were kept. Their text is now in the library twice. Sync once, then delete the old recordings by hand. The merged recording keeps the audio and the text. If you delete them before that sync, remove their text in SecondBrain too."
        }
        await reload()
        finished = true
        await finishCutting(ids: [first.id], token: token, job: job, summaryBackend: summaryBackend)
        return true
    }

    /// After a cut or merge: transcribe whatever has no transcript yet, and summarize the new parts.
    private func finishCutting(ids: [UUID], token: UUID? = nil, job: TranscriptionChoice?, summaryBackend: (any SummaryBackend)?) async {
        // The transcriptions can take long, so the next cut may start meanwhile.
        if let token { cutting.end(token) }
        await processPendingTranscriptions(job: job, summaryBackend: summaryBackend)
        guard let summaryBackend else { return }
        for id in ids {
            if let recording = recordings.first(where: { $0.id == id }), !recording.transcriptSegments.isEmpty, recording.latestSummary == nil {
                await summarizeAutomatically(recording, backend: summaryBackend)
            }
        }
    }
}
