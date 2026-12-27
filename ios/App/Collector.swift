import Combine
import Foundation
import PendantKit

/// Collects the pages from the Pendant.
@MainActor
final class Collector {
    /// The name that the test app used, so that iOS gives this app the connection it had.
    let client = PendantClient(restoreIdentifier: "capital.sureka.pendant.phonetest.central")
    /// Something on the screen or in the list of problems may have changed.
    var changed: () -> Void = {}
    var pagesMayHaveArrived: () -> Void = {}
    /// Set in `Freeing+Client.swift`. Until then, nothing is freed.
    var wantsFreeing: @MainActor () -> Bool = { false }
    var mayFree: @MainActor (PendantPageIdentity, String) -> Bool = { _, _ in false }
    var wantsCheckpoints: @MainActor () -> Bool = { false }
    /// Gets the outcome of each checkpoint.
    var checkpointEnded: (String) -> Void = { _ in }
    var readBegins: () -> Void = {}
    private(set) var isSyncing = false
    /// When the last read ended, and if it brought everything.
    private(set) var lastSync: Date?
    private(set) var lastSyncWasComplete = false
    /// Nil when the Pendant is not being read.
    var progress: CopyProgress? { isReading ? CopyProgress(received: client.syncPagesReceived, onPendant: client.deviceStatus?.usedPages, freed: client.syncPagesFreed) : nil }
    private var isReading = false
    /// The newest page on the Pendant when the last sync began. Nil when that sync missed anything, or the connection was lost.
    private(set) var newestOfFullSync: Int?

    private let journal: Journal
    private var plan = SyncPlan()
    private var firstNew: FirstNewPage?
    private var watching: Set<AnyCancellable> = []
    private var lastState = PendantClientState.disabled
    private var lastSkip: String?
    private var lastReason: (kind: String, date: Date)?

    init(journal: Journal) {
        self.journal = journal
        // `Published` gives a value before it is set. The log needs each value in its order; the rest looks afterwards.
        client.$candidates.sink { $0.forEach { journal.hide(name: $0.name) } }.store(in: &watching)
        client.$connectedName.sink { journal.hide(name: $0) }.store(in: &watching)
        client.$lastEvent.sink { [weak self] in self?.noteReason($0) }.store(in: &watching)
        client.$state.sink { [weak self] in self?.stateChanges(to: $0) }.store(in: &watching)
        client.$needsPairingReset.removeDuplicates().dropFirst().sink { journal.note("pairing must be repaired=\($0)") }.store(in: &watching)
        client.$needsAddingAgain.removeDuplicates().dropFirst().sink { journal.note("pendant not known to the system=\($0)") }.store(in: &watching)
        client.$batteryPercent.compactMap { $0 }.removeDuplicates().sink { journal.note("pendant battery=\($0)%") }.store(in: &watching)
        client.$pageVaultError.map { $0 != nil }.removeDuplicates().dropFirst().sink { journal.note("problem with the stored pages=\($0)") }.store(in: &watching)
        client.objectWillChange.sink { [weak self] in Task { self?.changed() } }.store(in: &watching)
        client.onPayload = { [weak self] _ in
            self?.seeCounters()
            self?.pagesMayHaveArrived()
        }
        client.onCheckpoint = { [weak self] in self?.note($0) }
    }

    /// The same reason for no command can come every 15 seconds, so it gives one line.
    private func note(_ checkpoint: PendantCheckpoint) {
        if let through = checkpoint.through {
            lastSkip = nil
            journal.note("checkpoint through=\(through) pages=\(checkpoint.pages) outcome=\(checkpoint.outcome) seconds=\(String(format: "%.1f", checkpoint.seconds))")
        } else if lastSkip != checkpoint.outcome {
            lastSkip = checkpoint.outcome
            journal.note("checkpoint without a command: \(checkpoint.outcome)")
        }
        checkpointEnded(checkpoint.outcome)
    }

    /// Bluetooth is on and allowed.
    var bluetoothIsOn: Bool { ![.disabled, .bluetoothUnavailable, .unauthorized].contains(client.state) }

    /// When the app opens, and when it runs again after iOS suspended it.
    func wake() {
        client.reconnectIfNeeded()
        syncIfNeeded()
    }

    /// `asked`: the person pressed the button.
    func syncIfNeeded(asked: Bool = false) {
        guard client.state == .ready, !isSyncing, plan.begin(.now, asked: asked) else { return }
        isSyncing = true // at once, so that no second sync begins before the task runs
        Task {
            await whileBusy { await sync() }
            syncIfNeeded() // a new connection may have come meanwhile
        }
    }

    /// While the connection stays, one sync in this time is enough to free space.
    static let freeingPause: TimeInterval = 3 * 3_600
    func isDueForFreeing(at now: Date) -> Bool {
        client.state == .ready && !isSyncing && lastSync.map { abs(now.timeIntervalSince($0)) >= Self.freeingPause } ?? false
    }

    /// Nil when a sync runs.
    func testFreeing(through index: Int, mayFree: @escaping @MainActor (PendantPageIdentity, String) -> Bool) async -> FreeingTestResult? {
        guard !isSyncing else { return nil }
        return await whileBusy {
            let time = ExtraTime("Test the freeing") { [journal] in journal.note("free test: iOS ended the extra time") }
            defer { time.end() }
            return await client.testFreeing(through: index, mayFree: mayFree)
        }
    }

    /// A whole read of the Pendant, with one command for exactly so many pages while it runs. Nil when a sync runs.
    func testDuringCopy(pages: Int, mayFree: @escaping @MainActor (PendantPageIdentity, String) -> Bool) async -> FreeingTestResult? {
        guard client.state == .ready, !isSyncing, plan.begin(.now, asked: true) else { return nil }
        return await whileBusy {
            let time = ExtraTime("Test during a copy") { [journal] in journal.note("copy test: iOS ended the extra time") }
            defer { time.end() }
            isReading = true
            defer { isReading = false }
            lastSkip = nil
            newestOfFullSync = nil
            let result = await client.testFreeingDuringRead(pages: pages, mayFree: mayFree)
            (lastSync, lastSyncWasComplete) = (.now, client.lastOutcome?.completedRead ?? false)
            plan.ended(client.lastOutcome, freed: client.syncPagesFreed, at: .now)
            pagesMayHaveArrived()
            return result
        }
    }

    /// Every read and every delete command runs in here. At the end, the app looks one time at what is true then.
    func whileBusy<Result>(_ work: () async -> Result) async -> Result {
        isSyncing = true
        let result = await work()
        isSyncing = false
        changed()
        return result
    }

    private func sync() async {
        let time = ExtraTime("Read the Pendant") { [journal] in journal.note("sync: iOS ended the extra time") }
        defer { time.end() }
        journal.note("sync start")
        readBegins()
        isReading = true
        defer { isReading = false }
        let started = Date.now, newest = client.deviceStatus.flatMap(Self.newest)
        newestOfFullSync = nil
        lastSkip = nil
        firstNew = FirstNewPage(received: client.syncPagesReceived, new: client.syncPagesNew)
        // The last packets of a sync can be stored after the last call of `onPayload`.
        let counting = Task { while !Task.isCancelled { try? await Task.sleep(for: .seconds(1)); seeCounters() } }
        let (details, outcome) = await client.syncStoredPages(freeAfterSync: wantsFreeing, mayFree: mayFree, checkpoints: wantsCheckpoints)
        counting.cancel()
        let ended = Date.now
        lastSync = ended
        lastSyncWasComplete = outcome?.completedRead ?? false
        if let outcome, outcome.completedRead, outcome.missing == 0, outcome.failures == 0, outcome.encrypted == 0, outcome.unreadable == 0, client.state == .ready {
            // Without a number from before the sync, the one from now: then later pages must be confirmed too, which is stricter.
            newestOfFullSync = newest ?? client.deviceStatus.flatMap(Self.newest)
        }
        if outcome != nil { seeCounters() }
        plan.ended(outcome, freed: client.syncPagesFreed, at: ended)
        func clock(_ date: Date) -> String { ClockText.of(date, beside: ended, in: .current) }
        let times = "from=\(clock(started)) to=\(clock(ended))"
        let next = plan.nextTry.map { " next-try-in=\(Int($0.timeIntervalSinceNow.rounded()))s" } ?? ""
        if let outcome {
            let first = firstNew?.date.map { "first-new-page=\(clock($0)) read-before-it=\(firstNew?.readBefore ?? 0)" } ?? "first-new-page=none"
            journal.note("sync end \(times) finish=\(outcome.finish) received=\(outcome.received) on-pendant=\(outcome.target.map(String.init) ?? "unknown") "
                + "new=\(client.syncPagesNew) \(first) missing=\(outcome.missing) failures=\(outcome.failures) encrypted=\(outcome.encrypted) "
                + "unreadable=\(outcome.unreadable) freed=\(client.syncPagesFreed)\(wantsFreeing() ? " freeing=\(PhoneText.of(client.lastCleanup ?? "none"))" : "") seconds=\(Int(ended.timeIntervalSince(started)))\(next)")
        } else {
            journal.note("sync did not run \(times): \(details)\(next)")
        }
        firstNew = nil
        pagesMayHaveArrived()
    }

    private static func newest(_ status: PendantDeviceStatus) -> Int? {
        guard let oldest = status.oldestFlashPage, let used = status.usedPages, used > 0 else { return nil }
        return oldest + used - 1
    }

    private func seeCounters() { firstNew?.see(received: client.syncPagesReceived, new: client.syncPagesNew, at: .now) }

    private func stateChanges(to state: PendantClientState) {
        guard state != lastState else { return }
        lastState = state
        journal.note("pendant \(state)")
        guard state == .ready else { return newestOfFullSync = nil }
        plan.becameReady()
        Task { syncIfNeeded() }
    }

    /// Why a connection ended or did not come. The other events are progress.
    private func noteReason(_ event: String) {
        let beginnings = ["Disconnected", "Connection failed", "The pendant did not", "The pendant and this", "Pairing did not", "Waiting for pendant pairing",
                          "Service discovery", "Characteristic discovery", "Could not", "Pendant write failed", "Pendant update failed",
                          "The Pendant is not known", "This device", "Stopped reading", "Bluetooth permission", "Bluetooth is unavailable", "Bluetooth is not ready"]
        guard beginnings.contains(where: event.hasPrefix) else { return }
        // One for each page that fails would fill the log.
        let kind = event.filter { !$0.isNumber }
        if let lastReason, lastReason.kind == kind, lastReason.date.timeIntervalSinceNow > -60 { return }
        lastReason = (kind, .now)
        journal.note("reason: \(event)")
    }
}
