import Combine
import Domain
import Foundation
import PendantKit

/// The Mac's side of the link with the iPhone app: who collects, the key, the server, and what happens after new pages.
/// The rules are in `PendantKit` (`PhoneLinkServer`, `PhonePageStore`, `PhoneSnapshot`), where the tests reach them.
@MainActor
final class PhoneLinkController: ObservableObject {
    /// With `iPhone`, the Mac never connects to the Pendant.
    @Published private(set) var collector: PendantCollector
    @Published private(set) var key: String?
    @Published private(set) var state = PhoneLinkServer.State.stopped
    @Published private(set) var contact: PhoneContact
    /// Why the key cannot be used or saved.
    @Published private(set) var keyProblem: String?

    private let client: PendantClient
    private let library: LibraryController
    private let settings: AppSettingsController
    private let sync: PendantSyncCoordinator
    private let defaults: UserDefaults
    private let port: Int
    private let keyFile: PhoneLinkKeyFile
    private let logFile = PhoneLogFile(folder: FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Logs/\(AppIdentity.displayName)", isDirectory: true))
    private let audio: PhoneAudioCache
    private var server: PhoneLinkServer?
    private var pageStore: PhonePageStore?
    private var imports: SpacedWork?
    private var failedImports = 0
    private var started = false
    private var subscriptions: Set<AnyCancellable> = []
    private let activity = BackgroundActivityHold(
        // Without this, macOS slows down an app that has no window, and the iPhone waits for its answers.
        begin: { ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Waiting for the iPhone") },
        end: { ProcessInfo.processInfo.endActivity($0) })

    init(client: PendantClient, library: LibraryController, settings: AppSettingsController, sync: PendantSyncCoordinator, defaults: UserDefaults = .standard) {
        self.client = client
        self.library = library
        self.settings = settings
        self.sync = sync
        self.defaults = defaults
        collector = .load(from: defaults)
        port = PendantCollector.port(from: defaults)
        contact = .load(from: defaults)
        keyFile = PhoneLinkKeyFile(libraryFolder: library.libraryFolder)
        audio = PhoneAudioCache(libraryFolder: library.libraryFolder)
        do { key = try keyFile.load() } catch { keyProblem = "The key of the iPhone (\(PhoneLinkKeyFile.fileName) in the library folder) could not be read. Make a new key." }
    }

    /// Safe to call more than once.
    func start() {
        guard !started else { return }
        started = true
        // 15 seconds of quiet, so that a row of uploads gives one import. Then not again for 5 minutes: each import
        // also starts transcription, which works on a recording that still grows.
        imports = SpacedWork(settle: 15, interval: 300, retry: 900) { [weak self] in await self?.importPages() ?? true }
        // A copy of deleted audio must go too.
        library.$recordings.dropFirst().debounce(for: .seconds(2), scheduler: DispatchQueue.main).sink { [audio, library] recordings in
            guard library.hasLoaded else { return }
            Task { await audio.removeAll(except: recordings) }
        }.store(in: &subscriptions)
        startServer()
        if collector == .iPhone { imports?.request() }
    }

    // MARK: - Settings

    func setCollector(_ new: PendantCollector) {
        guard new != collector else { return }
        collector = new
        new.save(to: defaults)
        if new == .iPhone {
            client.disable()
            if key == nil, keyProblem == nil { makeNewKey() }
            imports?.request()
        } else {
            client.enableIfRemembered()
        }
    }

    /// The old key stops working at once.
    func makeNewKey() {
        let new = PhoneLinkCode.newKey()
        do { try keyFile.save(new) } catch { keyProblem = "The new key could not be saved."; return }
        keyProblem = nil
        key = new
        startServer()
    }

    func removePhone() {
        // The server stops also when the file cannot be removed.
        key = nil
        startServer()
        do { try keyFile.remove(); keyProblem = nil } catch { keyProblem = "The key could not be removed, so it works again after the next start." }
    }

    /// Nil while there is no key or no Tailscale address.
    var linkCode: PhoneLinkCode? {
        guard let key, case .listening(let host, let port) = state else { return nil }
        return PhoneLinkCode(host: host, port: port, key: key)
    }

    // MARK: - Server

    private func startServer() {
        let old = server
        server = nil
        state = .stopped
        activity.setHolding(key != nil)
        guard let key else { Task { await old?.stop() }; return }
        // Only the newest server may change what the app shows.
        let id = UUID()
        serverID = id
        let new = PhoneLinkServer(port: port, key: key, handlers: handlers()) { [weak self] state in
            Task { @MainActor in if self?.serverID == id { self?.state = state } }
        }
        server = new
        Task {
            await old?.stop()
            await new.start()
        }
    }
    private var serverID = UUID()

    private enum Problem: Error { case notReady }

    /// Opened at the first use, because a large vault takes a while. Tried again when it failed.
    private func pages() async throws -> PhonePageStore {
        if let pageStore { return pageStore }
        let folder = library.libraryFolder
        let opened = try await Task.detached(priority: .userInitiated) { try PhonePageStore(libraryFolder: folder) }.value
        if let pageStore { return pageStore }
        pageStore = opened
        return opened
    }

    private func handlers() -> PhoneLinkHandlers {
        let root = library.libraryFolder, logFile = logFile
        return PhoneLinkHandlers(
            hello: { [weak self] in
                guard let self else { throw Problem.notReady }
                return HelloAnswer(pendantID: try await self.pages().pendantID(), macCollects: await self.collector == .mac)
            },
            pages: { [weak self] bundle in
                guard let self else { throw Problem.notReady }
                let result = try await self.pages().store(bundle)
                if result.newPages > 0 { await self.stored(result.newPages) }
                return result.answer
            },
            library: { known in try PhoneSnapshot.make(root: root, imported: ImportedPages(folder: root), known: known) },
            audio: { [weak self] id in
                guard let self else { throw Problem.notReady }
                return try await self.audioCopy(of: id)
            },
            changes: { [weak self] changes in
                guard let self else { throw Problem.notReady }
                return try await self.apply(changes)
            },
            log: { text in try logFile.append(text) },
            contact: { [weak self] in Task { @MainActor in self?.noteContact() } })
    }

    private func noteContact(newPages: Int = 0) {
        contact.note(newPages: newPages, at: Date())
        contact.save(to: defaults)
    }

    private func stored(_ newPages: Int) {
        noteContact(newPages: newPages)
        imports?.request()
    }

    private func apply(_ changes: [PhoneChange]) async throws -> [ChangeAnswer] {
        try await library.applyPhoneChanges(changes, encounterGapMilliseconds: settings.encounterGapMilliseconds, job: settings.transcriptionChoice,
                                            summaryBackend: settings.autoSummarize ? settings.summaryBackend : nil)
    }

    private func audioCopy(of id: UUID) async throws -> URL? {
        await library.waitForStartup()
        guard let recording = await library.allRecordings().first(where: { $0.id == id }), recording.mediaRelativePath != nil else { return nil }
        guard let source = await library.mediaURL(for: recording), !source.hasDirectoryPath else { throw Problem.notReady }
        return try await audio.copy(of: source, for: recording)
    }

    /// Returns false to try again later. After three failures it waits for the next new pages: an import of a vault
    /// with a lasting problem reads all of it every time.
    private func importPages() async -> Bool {
        await library.waitForStartup()
        guard let store = try? await pages() else { return false }
        let root = library.libraryFolder
        // Noted before the import, so that a page that arrives while it runs does not count as seen.
        let seen = await store.highestPages(deleted: library.deletedPages)
        guard await sync.importFromPhone(library: library, settings: settings) else {
            failedImports += 1
            guard failedImports >= 3 else { return false }
            failedImports = 0
            return true
        }
        failedImports = 0
        var imported = ImportedPages(folder: root)
        let before = imported
        imported.add(seen)
        if imported != before { try? imported.save(in: root) }
        return true
    }
}

extension PhoneLinkController {
    /// For the menu bar icon.
    var phoneStatus: AppStatusInput.Phone {
        if key == nil { return .problem(keyProblem ?? "No iPhone is linked. Open Settings to link it.") }
        switch state {
        case .waitingForAddress: return .problem("The iPhone cannot reach this Mac: Tailscale is not connected.")
        case .failed: return .problem("The iPhone cannot reach this Mac: the port \(port) could not be opened. Trying again.")
        case .stopped, .listening: return .ready
        }
    }
}
