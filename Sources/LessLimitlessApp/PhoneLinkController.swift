import AppKit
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

    /// The second way for the same messages. Off until a person turns it on.
    let cloud: CloudLinkController

    /// Takes live audio from the iPhone. Set before `start`.
    var onLive: ((LiveRequest) async -> LiveAnswer)?

    /// Something new is in the inbox.
    var onInbox: (() -> Void)?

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
    private var nextLook: Task<Void, Never>?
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
        cloud = CloudLinkController(library: library, defaults: defaults)
        library.waitsForLatePages = collector == .iPhone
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
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification).sink { [weak self] _ in
            Task { @MainActor in
                guard let server = self?.server else { return }
                await server.renew()
            }
        }.store(in: &subscriptions)
        startServer()
        cloud.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &subscriptions)
        cloud.start(handlers(), knows: { [weak self] mark in await self?.key.map { CloudMark.of($0) == mark } ?? false }) { [logFile] text in try? logFile.append("\(Date().ISO8601Format()) [Mac] \(text)") }
        if collector == .iPhone { imports?.request() }
    }

    // MARK: - Settings

    func setCollector(_ new: PendantCollector) {
        guard new != collector else { return }
        collector = new
        new.save(to: defaults)
        library.waitsForLatePages = new == .iPhone
        if new == .iPhone {
            client.disable()
            if key == nil, keyProblem == nil, !cloud.isOn { makeNewKey() } // with iCloud, no code is needed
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

    var routes: PhoneRoutes { PhoneRoutes(tailscale: key != nil, iCloud: cloud.isOn) }

    func removePhone(stopBoth: Bool = false) {
        let remaining = routes.removingCode(stopBoth: stopBoth)
        cloud.set(remaining.iCloud)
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
            Task { @MainActor in if self?.serverID == id { self?.changed(to: state) } }
        }
        server = new
        Task {
            await old?.stop()
            await new.start()
        }
    }
    private var serverID = UUID()

    private func changed(to new: PhoneLinkServer.State) {
        state = new
        let text = switch new {
        case .stopped: "The server stopped."
        case .waitingForAddress: "Tailscale is not connected. The server waits."
        case .listening(_, let port): "The server listens on port \(port)."
        case .failed(let reason): "The server cannot listen on port \(port): \(reason). It tries again."
        }
        try? logFile.append("\(Date().ISO8601Format()) [Mac] \(text)")
    }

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
                return HelloAnswer(pendantID: try await self.pages().pendantID(), macCollects: await self.collector == .mac, mac: await self.cloud.macID())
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
            contact: { [weak self] in Task { @MainActor in self?.noteContact() } },
            live: { [weak self] in await self?.takeLive($0) },
            recordings: recordingHandlers(),
            assistant: { AssistantOfferSource().offer(AssistantOfferLines.chosen) })
    }

    /// Sound of all other devices. It never touches the pages of the Pendant.
    private func recordingHandlers() -> RecordingHandlers {
        let inbox = library.inbox, library = library
        return RecordingHandlers(
            states: { try await library.inboxStates() },
            store: { [weak self] bundle in
                let result = try await inbox.store(bundle)
                if !result.changed.isEmpty { await self?.inboxChanged() }
                return result.answer
            },
            // The mark is enough: the import completes the deletion, also after a stop of the app.
            delete: { [weak self] ids in
                try await Self.each(ids) { try await inbox.mark($0, as: .deleted) } then: { await self?.inboxChanged() }
            },
            importAgain: { [weak self] ids in
                try await Self.each(ids) { try await library.importAgain($0) } then: { await self?.inboxChanged() }
            })
    }

    /// One recording with a problem must not stop the others. The iPhone gets the first error and asks again.
    private nonisolated static func each(_ ids: [UUID], _ work: (UUID) async throws -> Void, then: () async -> Void) async throws {
        var problem: (any Error)?
        for id in ids { do { try await work(id) } catch { problem = problem ?? error } }
        await then()
        if let problem { throw problem }
    }

    private func inboxChanged() { onInbox?() }

    private func takeLive(_ request: LiveRequest) async -> LiveAnswer? { await onLive?(request) }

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
                                            summaryBackend: settings.automaticSummaryBackend)
    }

    func audioCopy(of id: UUID) async throws -> URL? {
        await library.waitForStartup()
        guard library.isOpen else { throw Problem.notReady }
        guard let recording = await library.allRecordings().first(where: { $0.id == id }), recording.mediaRelativePath != nil else { return nil }
        guard let source = await library.mediaURL(for: recording), !source.hasDirectoryPath else { throw Problem.notReady }
        return try await audio.copy(of: source, for: recording)
    }

    /// Takes the place of the time that was set before.
    private func importAgain(at date: Date?) {
        nextLook?.cancel()
        nextLook = date.map { date in
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(max(1, date.timeIntervalSinceNow + 1)))
                if !Task.isCancelled { self?.imports?.request() }
            }
        }
    }

    /// Returns false to try again later. After three failures it waits for an hour or the next new pages: an import of a
    /// vault with a lasting problem reads all of it every time.
    private func importPages() async -> Bool {
        await library.waitForStartup()
        let root = library.libraryFolder
        let result = await sync.importFromPhone(library: library, settings: settings)
        // Pages wait for missing ones before them. When the time is over, they are imported without them.
        importAgain(at: result?.nextLook)
        guard let result, result.error == nil else {
            failedImports += 1
            guard failedImports >= 3 else { return false }
            failedImports = 0
            importAgain(at: Date().addingTimeInterval(3_600)) // nobody may be at the Mac to do it
            return true
        }
        failedImports = 0
        var imported = ImportedPages(folder: root)
        let before = imported
        // Only what the import looked at: the iPhone shows the others as "Waiting for text".
        imported.add(ImportedPages((result.seen ?? []) + (result.seen == nil ? [] : library.deletedPages.pages.map(\.identity))))
        if imported != before { try? imported.save(in: root) }
        return true
    }
}

extension PhoneLinkController {
    /// For the menu bar icon.
    var phoneStatus: AppStatusInput.Phone {
        if let warning = AppProfileEnd.warning(end: AppProfileEnd.ofThisApp, now: .now) { return .problem(warning) }
        if cloud.isUsed { return .ready } // one way is enough
        if cloud.isOn, key == nil { return cloud.problem.map { .problem($0) } ?? .ready }
        if key == nil { return .problem(keyProblem ?? "No iPhone is linked. Open Settings to link it.") }
        switch state {
        case .waitingForAddress: return .problem("The iPhone cannot reach this Mac: Tailscale is not connected.")
        case .failed(let reason): return .problem("The iPhone cannot reach this Mac on port \(port): \(reason). Trying again.")
        case .stopped, .listening: return .ready
        }
    }
}
