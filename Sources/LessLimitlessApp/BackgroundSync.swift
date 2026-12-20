import AppKit
import Combine
import Foundation
import PendantKit

/// Keeps the pendant synced for as long as the app runs, with or without a window. It owns the one sync loop.
/// `App.init` creates it and calls `start()`; no view starts or stops anything.
@MainActor
final class BackgroundSync: ObservableObject {
    static let lastAlertKey = "Pendant.lastStaleSyncAlert"
    static let staleCheckInterval: TimeInterval = 15 * 60

    /// The last completed sync (time and number of new recordings, always together) and the problem to show.
    /// See `LastSyncState.after`. Kept across launches.
    @Published private(set) var lastSync: LastSyncState

    var lastSuccess: Date? { lastSync.lastSuccess }
    var lastProblem: String? { lastSync.problem }

    private let client: PendantClient
    private let library: LibraryController
    private let settings: AppSettingsController
    private let coordinator: PendantSyncCoordinator
    private let phone: PhoneLinkController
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
    /// What the loop does now, for `syncNow`. Nil when there is no loop (no Pendant is ready).
    private var phase: SyncNowPolicy.LoopPhase?
    private var staleCheckTask: Task<Void, Never>?
    private var lastAlert: Date?
    private var staleGate = StaleCheckGate(launchedAt: Date())
    /// Counts the loops made, so that an old, cancelled loop cannot change what belongs to the new one.
    private var loopGeneration = 0

    init(client: PendantClient, library: LibraryController, settings: AppSettingsController,
         coordinator: PendantSyncCoordinator, phone: PhoneLinkController, defaults: UserDefaults = .standard) {
        self.client = client
        self.library = library
        self.settings = settings
        self.coordinator = coordinator
        self.phone = phone
        self.defaults = defaults
        lastSync = LastSyncState.load(from: defaults)
        lastAlert = defaults.object(forKey: Self.lastAlertKey) as? Date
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
        // When the iPhone collects, the Mac must not even start Bluetooth: the Pendant works with one of them only.
        if phone.collector == .mac { client.enableIfRemembered() }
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
            Task { @MainActor in
                // The Pendant needs time to reconnect and sync before a missing sync means anything.
                self?.staleGate.noteWake(at: Date())
                if self?.phone.collector == .mac { self?.client.reconnectIfNeeded() }
            }
        }
        client.didForget.sink { [weak self] in self?.pendantForgotten() }.store(in: &subscriptions)
        startStaleSyncCheck()
        resumeWorkAtLaunch()
    }

    /// What a window used to start is done once at launch, after the library has loaded, with or without a window,
    /// in the old order: the speech encoder is prepared, clock anchors are filled in, then recordings that still wait
    /// are transcribed. A window does not repeat any of it.
    private func resumeWorkAtLaunch() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            await library.waitForStartup()
            // The warm-up has its own task. If whisper hangs, the backfill and the transcriptions do not wait for it.
            // It may overlap the first transcription. That is accepted.
            Task { @MainActor [settings] in await settings.warmUpEncoderIfNeeded() }
            await library.backfillClockAnchors(encounterGapMilliseconds: settings.encounterGapMilliseconds)
            await library.processPendingTranscriptions(
                job: settings.transcriptionChoice,
                summaryBackend: settings.autoSummarize ? settings.summaryBackend : nil
            )
        }
    }

    /// Every 15 minutes: one notification when no sync has worked for the limit in Settings. The first check is one
    /// interval after launch, and the wait does not count time asleep (the suspending clock), so a wake does not
    /// make it fire at once. A check that the quiet time after launch or wake skipped runs again when that quiet
    /// time ends, not 15 minutes later. Every pass of the inner loop waits first, so it cannot spin.
    private func startStaleSyncCheck() {
        staleCheckTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.staleCheckInterval), clock: .suspending)
                while !Task.isCancelled, let wait = await self?.alertIfSyncIsStale() {
                    try? await Task.sleep(for: .seconds(wait), clock: .suspending)
                }
            }
        }
    }

    /// Returns the seconds to wait before checking again when the quiet time skipped this check, else nil.
    private func alertIfSyncIsStale() async -> TimeInterval? {
        let start = Date()
        guard staleGate.begin(now: start) else { return staleGate.quietRemaining(now: start) }
        defer { staleGate.end() }
        let hours = settings.staleSyncLimitHours
        // When the iPhone collects, it tells the user itself.
        guard phone.collector == .mac, hours > 0, StaleSyncAlert.isDue(now: Date(), lastSuccess: lastSuccess, lastAlert: lastAlert, limitHours: hours) else { return nil }
        // `lastAlert` is only written when the system took the notification. If the user has not allowed
        // notifications, the next check tries again, and nothing is claimed that did not happen.
        let sent = await NotificationService.shared.post(title: "No Pendant sync for \(Int(hours)) hours",
                                                         body: "Open the Pendant menu to see what is wrong.")
        guard sent else { return nil }
        let now = Date()
        lastAlert = now
        defaults.set(now, forKey: Self.lastAlertKey)
        return nil
    }

    /// Sync now, also when automatic sync is off. The same loop runs it, so only one sync is ever running, and the
    /// delay to the next automatic one starts again afterwards. Does nothing while a sync runs or no pendant is ready.
    func syncNow() {
        switch SyncNowPolicy.action(isReady: client.state == .ready, phase: phase) {
        case .wakeNow:
            manualRequested = true
            delayTask?.cancel()
        case .remember:
            // The loop is waiting for an old import. It reads this when the import ends.
            manualRequested = true
        case .ignore:
            break
        }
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

    /// The user forgot the Pendant: old problems about it are gone, so the menu says it is not set up. The time of
    /// the last good sync stays.
    private func pendantForgotten() {
        guard lastSync.problem != nil else { return }
        lastSync.problem = nil
        lastSync.save(to: defaults)
    }

    private func stateChanged(to state: PendantClientState) {
        activity.setHolding(state == .ready)
        if state == .ready {
            if loop == nil {
                loopGeneration += 1
                let generation = loopGeneration
                loop = Task { await runLoop(generation: generation) }
            }
        } else {
            loop?.cancel() // also ends its wait; a sync or import already running finishes by itself
            loop = nil
            phase = nil
            manualRequested = false
        }
    }

    private func wakeLoop() {
        delayTask?.cancel()
    }

    private func runLoop(generation: Int) async {
        var delay = SyncSchedule.firstDelay
        while !Task.isCancelled {
            phase = .waiting
            await wait(delay)
            guard !Task.isCancelled, client.state == .ready else { return }
            // A sync from an old connection may still be importing. Wait for it to end, then sync at once.
            // A "Sync now" pressed meanwhile is kept in `manualRequested`.
            phase = .waitingForOldImport
            await coordinator.waitUntilIdle()
            guard !Task.isCancelled, client.state == .ready else { return }
            let manual = manualRequested
            phase = .syncing
            let attempt = await attemptSync(manual: manual)
            // A request for a sync that could not start (a cut is running) is kept for the retry.
            // Not for an old loop: its link is gone, and the request now belongs to the new loop.
            if attempt != .held, generation == loopGeneration { manualRequested = false }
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
        lastSync = lastSync.after(attempt, now: Date())
        lastSync.save(to: defaults)
        if attempt.completedReadAndImport {
            // Asked now and not at launch, so that the "no sync for 24 hours" notification can be shown later.
            Task { await NotificationService.shared.requestAuthorizationIfNeeded() }
        }
    }
}
