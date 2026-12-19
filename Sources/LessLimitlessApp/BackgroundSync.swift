import AppKit
import Combine
import Foundation
import PendantKit

/// Keeps the pendant synced for as long as the app runs, with or without a window. It owns the one sync loop.
/// `App.init` creates it and calls `start()`; no view starts or stops anything.
@MainActor
final class BackgroundSync: ObservableObject {
    static let lastSuccessKey = "Pendant.lastSuccessfulSync"

    /// When the last sync finished with a clean read and a clean import. Kept across launches.
    @Published private(set) var lastSuccess: Date?
    /// How many recordings the last import added, for an import that finished without an error.
    @Published private(set) var lastImportedCount = 0

    private let client: PendantClient
    private let library: LibraryController
    private let settings: AppSettingsController
    private let coordinator: PendantSyncCoordinator
    private let defaults: UserDefaults
    private let activity: BackgroundActivityHold

    private var started = false
    private var subscriptions: Set<AnyCancellable> = []
    private var wakeObserver: NSObjectProtocol?
    /// The loop of the current connection. Leaving `ready` cancels it; the next `ready` makes a new one.
    private var loop: Task<Void, Never>?
    /// The wait between syncs, only while the loop is in it. Cancelling this ends the wait and nothing else.
    private var delayTask: Task<Void, Never>?
    private var manualRequested = false

    init(client: PendantClient, library: LibraryController, settings: AppSettingsController,
         coordinator: PendantSyncCoordinator, defaults: UserDefaults = .standard) {
        self.client = client
        self.library = library
        self.settings = settings
        self.coordinator = coordinator
        self.defaults = defaults
        lastSuccess = defaults.object(forKey: Self.lastSuccessKey) as? Date
        // Allows the Mac to sleep when idle. It only keeps this process's timers running while the pendant is
        // connected, and is released as soon as it is not.
        activity = BackgroundActivityHold(
            begin: { ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Syncing the Pendant") },
            end: { ProcessInfo.processInfo.endActivity($0) }
        )
    }

    /// Safe to call more than once: only the first call does anything.
    func start() {
        guard !started else { return }
        started = true
        bindSettingsTheWorkNeeds()
        client.enableIfRemembered()
        client.$state.removeDuplicates().sink { [weak self] state in
            Task { @MainActor in self?.stateChanged(to: state) }
        }.store(in: &subscriptions)
        // Turning automatic sync on while connected syncs now, not after the rest of the old delay.
        settings.$autoSyncPendant.removeDuplicates().dropFirst().filter { $0 }.sink { [weak self] _ in
            Task { @MainActor in self?.wakeLoop() }
        }.store(in: &subscriptions)
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.client.reconnectIfNeeded() }
        }
    }

    /// Sync now, also when automatic sync is off. The same loop runs it, so only one sync is ever running, and the
    /// delay to the next automatic one starts again afterwards. Does nothing while a sync runs or no pendant is ready.
    func syncNow() {
        guard client.state == .ready, delayTask != nil else { return }
        manualRequested = true
        delayTask?.cancel()
    }

    /// Settings that the sync, the import and the transcription read from the library, and that a view used to set.
    private func bindSettingsTheWorkNeeds() {
        settings.$waitForSpeakerNames.sink { [weak library] wait in library?.holdSummariesForSpeakerNames = wait }
            .store(in: &subscriptions)
        settings.$encounterGapMinutes.sink { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in self.library.encounterGapMilliseconds = self.settings.encounterGapMilliseconds }
        }.store(in: &subscriptions)
    }

    private func stateChanged(to state: PendantClientState) {
        activity.setHolding(state == .ready)
        if state == .ready {
            if loop == nil { loop = Task { await runLoop() } }
        } else {
            loop?.cancel() // also ends its wait; a sync or import already running finishes by itself
            loop = nil
            manualRequested = false
        }
    }

    private func wakeLoop() {
        delayTask?.cancel()
    }

    private func runLoop() async {
        var delay = SyncSchedule.firstDelay
        while !Task.isCancelled {
            await wait(delay)
            guard !Task.isCancelled, client.state == .ready else { return }
            // A sync from an old connection may still be importing. Wait for it to end, then sync at once.
            await coordinator.waitUntilIdle()
            guard !Task.isCancelled, client.state == .ready else { return }
            let manual = manualRequested
            let attempt = await attemptSync(manual: manual)
            // A request for a sync that could not start (a cut is running) is kept for the retry.
            if attempt != .held { manualRequested = false }
            record(attempt)
            delay = attempt.nextDelay
        }
    }

    /// Ends early when `syncNow` or the setting cancels `delayTask`, and when the loop itself is cancelled.
    private func wait(_ seconds: TimeInterval) async {
        guard seconds > 0 else { return }
        let sleeper = Task<Void, Never> { try? await Task.sleep(for: .seconds(seconds)) }
        delayTask = sleeper
        await withTaskCancellationHandler { await sleeper.value } onCancel: { sleeper.cancel() }
        if delayTask == sleeper { delayTask = nil }
    }

    private func attemptSync(manual: Bool) async -> SyncAttempt {
        guard manual || settings.autoSyncPendant else { return .skipped }
        return await coordinator.sync(client: client, library: library, settings: settings, automatic: !manual)
    }

    private func record(_ attempt: SyncAttempt) {
        if let count = attempt.completedImportCount { lastImportedCount = count }
        if attempt.isSuccess {
            let now = Date()
            lastSuccess = now
            defaults.set(now, forKey: Self.lastSuccessKey)
        }
    }
}
