import Combine
import Domain
import Foundation
import PendantKit

/// The Mac's side of live audio in the app: it joins the hub, the engine and the page. The rules are in `PendantKit`
/// (`LiveHub`, `LiveScribe`, `LiveSender`), where the tests reach them. It never starts Bluetooth.
@MainActor
final class LiveController: ObservableObject {
    enum Model: Equatable { case ready, missing, downloading, failed }

    /// The languages of this session. Settings has the ones to begin with.
    @Published private(set) var languages: [String]
    @Published private(set) var models: [LiveRecognizer: Model] = [:]
    @Published private(set) var onlyInTheFinalTranscript: [String] = []
    /// This Mac collects by itself and sends its own live audio.
    @Published private(set) var isOnHere = false
    let scribe: LiveScribe

    private let hub = LiveHub()
    private let client: PendantClient
    private let library: LibraryController
    private let settings: AppSettingsController
    private let sender: LiveSender
    private var source = PendantStreamSource()
    private var ticking: Task<Void, Never>?
    private var subscriptions: Set<AnyCancellable> = []
    private let activity = BackgroundActivityHold(
        begin: { ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Live audio") },
        end: { ProcessInfo.processInfo.endActivity($0) })
    /// A person who only reads does not touch the Mac, and it must not go to sleep then.
    private let awake = BackgroundActivityHold(
        begin: { ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Live text") },
        end: { ProcessInfo.processInfo.endActivity($0) })
    private let screenOn = BackgroundActivityHold(
        begin: { ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleDisplaySleepDisabled], reason: "Live text on the screen") },
        end: { ProcessInfo.processInfo.endActivity($0) })
    /// A forgotten session without audio does not keep the Mac awake.
    private static let awakeAfterAudio: TimeInterval = 5 * 60
    private var lastAudio = Date.distantPast
    var isPageVisible = false

    init(client: PendantClient, library: LibraryController, settings: AppSettingsController) {
        self.client = client
        self.library = library
        self.settings = settings
        let languages = settings.spokenLanguages
        self.languages = languages
        sender = LiveSender { [hub] in .taken(await hub.receive($0, now: Date())) }
        let chosen = Chosen(languages)
        self.chosen = chosen
        scribe = LiveScribe(store: LiveTextStore(libraryFolder: library.libraryFolder), transcriber: AppleLiveTranscriber()) {
            var ready: [LiveRecognizer] = []
            for recognizer in LivePlan.recognizers(for: chosen.languages, offered: await AppleLiveTranscriber.offered())
            where await AppleLiveTranscriber.isInstalled(recognizer) { ready.append(recognizer) }
            return ready
        }
    }

    /// What the plan of the scribe reads, so that the scribe does not hold this controller.
    @MainActor private final class Chosen {
        var languages: [String]
        init(_ languages: [String]) { self.languages = languages }
    }
    private let chosen: Chosen

    func start() {
        scribe.onChange = { [weak self] in self?.objectWillChange.send() }
        Task { [hub, scribe] in for await event in hub.events { await scribe.handle(event) } }
        settings.$spokenLanguages.dropFirst().sink { [weak self] new in Task { @MainActor in self?.setLanguages(new) } }.store(in: &subscriptions)
        library.onDeleted = { [scribe] in scribe.deleteLines(of: $0) }
        library.$recordings.debounce(for: .seconds(2), scheduler: DispatchQueue.main).sink { [library, scribe] recordings in
            guard library.hasLoaded else { return }
            scribe.clean(recordings: recordings, now: Date())
        }.store(in: &subscriptions)
        scribe.closeOpenSessions()
        lookAtModels()
    }

    // MARK: - Audio

    /// From the iPhone, through the server.
    func receive(_ request: LiveRequest) async -> LiveAnswer {
        let answer = await hub.receive(request, now: Date())
        tick()
        return answer
    }

    func goLiveHere() {
        guard !isOnHere else { return }
        source = PendantStreamSource()
        sender.start(now: Date())
        isOnHere = true
        client.onStoredPage = { [weak self] page in
            guard let self else { return }
            sender.take(source.take(page, now: Date()), now: Date())
        }
        tick()
    }

    /// The safe copy goes on.
    func stop() {
        Task {
            await hub.stop(now: Date())
            await sender.stop(now: Date())
            endHere()
        }
    }

    private func endHere() {
        guard isOnHere else { return }
        client.onStoredPage = nil
        isOnHere = false
    }

    /// Runs only while there is a session.
    private func tick() {
        guard ticking == nil else { return }
        activity.setHolding(true)
        ticking = Task {
            repeat {
                await sender.tick(now: Date())
                await hub.tick(now: Date())
                scribe.tick(now: Date())
                if !sender.isOn { endHere() }
                keepAwake()
                try? await Task.sleep(for: .seconds(1))
            } while await isBusy()
            ticking = nil
            activity.setHolding(false)
            awake.setHolding(false)
            screenOn.setHolding(false)
        }
    }

    private func keepAwake() {
        switch scribe.state {
        case .live, .catchingUp: lastAudio = Date()
        case .none, .noNewAudio, .wrongClock, .noContact: break
        }
        let isNeeded = Date().timeIntervalSince(lastAudio) < Self.awakeAfterAudio
        awake.setHolding(isNeeded)
        screenOn.setHolding(isNeeded && isPageVisible)
    }

    private func isBusy() async -> Bool {
        let hasSession = await hub.hasSession
        return hasSession || sender.isOn
    }

    // MARK: - Languages

    func set(_ language: String, _ isOn: Bool) { setLanguages(SpokenLanguages.setting(language, isOn, in: languages)) }

    private func setLanguages(_ new: [String]) {
        guard new != languages else { return }
        languages = new
        chosen.languages = new
        lookAtModels()
        Task { await scribe.changeLanguages() }
    }

    private func lookAtModels() {
        let languages = languages
        Task {
            let offered = await AppleLiveTranscriber.offered()
            var found: [LiveRecognizer: Model] = [:]
            for recognizer in LivePlan.recognizers(for: languages, offered: offered) {
                let isDownloading = models[recognizer] == .downloading
                found[recognizer] = await AppleLiveTranscriber.isInstalled(recognizer) ? .ready : isDownloading ? .downloading : .missing
            }
            guard languages == self.languages else { return }
            models = found
            onlyInTheFinalTranscript = LivePlan.onlyInTheFinalTranscript(languages, offered: offered)
        }
    }

    /// Only after a click. The model comes from Apple.
    func download(_ recognizer: LiveRecognizer) {
        guard models[recognizer] != .downloading else { return }
        models[recognizer] = .downloading
        Task {
            do {
                try await AppleLiveTranscriber.download(recognizer, plan: Set(models.keys.map(\.locale)))
                if models[recognizer] != nil { models[recognizer] = .ready }
                await scribe.changeLanguages()
            } catch { if models[recognizer] != nil { models[recognizer] = .failed } }
        }
    }

    func title(of recording: UUID) -> String? { library.recordings.first { $0.id == recording }?.title }
}
