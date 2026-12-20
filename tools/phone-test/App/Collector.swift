import Combine
import Foundation
import PendantKit

/// Collects the pages from the Pendant. It frees nothing on the Pendant.
@MainActor
final class Collector {
    let client = PendantClient(restoreIdentifier: "capital.sureka.pendant.phonetest.central")
    /// Something on the screen or in the list of problems may have changed.
    var changed: () -> Void = {}
    var pagesMayHaveArrived: () -> Void = {}

    private let journal: Journal
    private var plan = SyncPlan()
    private var firstNew: FirstNewPage?
    private var watching: Set<AnyCancellable> = []
    private var lastState = PendantClientState.disabled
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
        guard client.state == .ready, plan.begin(.now, asked: asked) else { return }
        Task { await sync() }
    }

    private func sync() async {
        let time = ExtraTime("Read the Pendant") { [journal] in journal.note("sync: iOS ended the extra time") }
        defer { time.end() }
        journal.note("sync start")
        let started = Date.now
        firstNew = FirstNewPage(received: client.syncPagesReceived, new: client.syncPagesNew)
        // The last packets of a sync can be stored after the last call of `onPayload`.
        let counting = Task { while !Task.isCancelled { try? await Task.sleep(for: .seconds(1)); seeCounters() } }
        let (details, outcome) = await client.syncStoredPages { false }
        counting.cancel()
        let ended = Date.now
        if outcome != nil { seeCounters() }
        plan.ended(complete: outcome?.completedRead ?? false, at: ended)
        func clock(_ date: Date) -> String { ClockText.of(date, beside: ended, in: .current) }
        let times = "from=\(clock(started)) to=\(clock(ended))"
        let next = plan.nextTry.map { " next-try-in=\(Int($0.timeIntervalSinceNow.rounded()))s" } ?? ""
        if let outcome {
            let first = firstNew?.date.map { "first-new-page=\(clock($0)) read-before-it=\(firstNew?.readBefore ?? 0)" } ?? "first-new-page=none"
            journal.note("sync end \(times) finish=\(outcome.finish) received=\(outcome.received) on-pendant=\(outcome.target.map(String.init) ?? "unknown") "
                + "new=\(client.syncPagesNew) \(first) missing=\(outcome.missing) failures=\(outcome.failures) encrypted=\(outcome.encrypted) "
                + "unreadable=\(outcome.unreadable) seconds=\(Int(ended.timeIntervalSince(started)))\(next)")
        } else {
            journal.note("sync did not run \(times): \(details)\(next)")
        }
        firstNew = nil
        if plan.hasStopped { journal.note("syncs stopped after \(SyncPlan.pauses.count + 1) failures: waiting for the next connection or Sync now") }
        pagesMayHaveArrived()
        changed()
        syncIfNeeded() // a new connection may have come meanwhile
    }

    private func seeCounters() { firstNew?.see(received: client.syncPagesReceived, new: client.syncPagesNew, at: .now) }

    private func stateChanges(to state: PendantClientState) {
        guard state != lastState else { return }
        lastState = state
        journal.note("pendant \(state)")
        guard state == .ready else { return }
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
