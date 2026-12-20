import AppKit
import Foundation
import PendantKit

/// Runs a pendant sync: read pages, optionally free them, import into the library, queue
/// transcription. One place for the Sync button, the Pendant menu and automatic sync.
@MainActor
final class PendantSyncCoordinator: ObservableObject {
    enum Phase { case reading, importing }

    @Published private(set) var phase: Phase?
    @Published private(set) var statusText: String?

    var isSyncing: Bool { phase != nil }

    /// Read everything stored on the pendant, free it if the setting says so, then import.
    /// The only way to run a sync: `BackgroundSync` calls it for the automatic and the manual ones.
    /// Returns what happened, so the caller never has to read a result that belongs to an older sync.
    func sync(client: PendantClient, library: LibraryController, settings: AppSettingsController, automatic: Bool = false) async -> SyncAttempt {
        guard client.state == .ready else { return .skipped }
        // `BackgroundSync` waits for a running sync (`waitUntilIdle`) before it comes here, so a busy phase is only
        // a race; the short retry is enough for it.
        guard phase == nil, !library.isCuttingConversations else { return .held }
        statusText = nil
        phase = .reading
        let read = await client.syncStoredPages(freeAfterSync: { settings.freePendantStorageAfterSync }, mayFree: { _, _ in true })
        guard let outcome = read.outcome else {
            phase = nil
            return .skipped
        }
        // The user began cutting conversations during the read. The pages are safe in the vault and the next
        // import takes them, so wait for the cut to end, like a sync that could not start.
        if library.isCuttingConversations {
            phase = nil
            statusText = "Pages read from the Pendant. They will be imported after the cut." + " " + read.details
            return .held
        }
        // The pendant's pages are already in the vault, so a lost link or a cancelled loop must not stop the
        // import half way. It runs in a task of its own, which a cancelled caller cannot cancel.
        let imported = await Task { @MainActor in
            await self.importToLibrary(client: client, library: library, settings: settings, automatic: automatic, note: " " + read.details)
        }.value
        // `imported` is the number of new recordings: one that only grew is not new.
        return .completed(outcome, imported: imported.created, importFailed: imported.error != nil, importError: imported.error)
    }

    /// Returns when no sync or import is running. Ends early if the caller is cancelled.
    func waitUntilIdle() async {
        if phase != nil { _ = await $phase.values.first(where: { $0 == nil }) }
    }

    private func importToLibrary(
        client: PendantClient, library: LibraryController, settings: AppSettingsController,
        automatic: Bool, note: String
    ) async -> PendantImportResult {
        phase = .importing
        defer { Task { await client.refreshStoredPageCount() } }
        let imported = await library.syncPendant(deviceName: client.connectedName ?? "Pendant", encounterGapMilliseconds: settings.encounterGapMilliseconds)
        // Success comes from this import's own result. `errorMessage` is shared, and other work sets and clears it.
        if let error = imported.error {
            statusText = error + note
        } else {
            let result = imported.count > 0 ? "Synced \(imported.count) recording(s)." : "No new recordings to sync."
            statusText = result + note
        }
        phase = nil
        if automatic, imported.created > 0, !NSApplication.shared.isActive {
            notify("Pendant synced", body: "\(imported.created) new recording(s) added to your library.")
        }
        // In a task of its own: transcribing can take an hour, and the next sync must not wait for it. The queue
        // finds recordings by itself, so it needs nothing from this call, and a second one is refused while it runs.
        let job = settings.transcriptionChoice
        let backend = settings.autoSummarize ? settings.summaryBackend : nil
        Task { await library.processPendingTranscriptions(job: job, summaryBackend: backend) }
        return imported
    }

    /// Imports the pages that the iPhone sent, and starts the transcription. Nil when it could not start: try again.
    func importFromPhone(library: LibraryController, settings: AppSettingsController) async -> PendantImportResult? {
        await waitUntilIdle()
        guard phase == nil, !library.isCuttingConversations else { return nil }
        phase = .importing
        statusText = nil
        let imported = await library.syncPendant(deviceName: "Pendant", encounterGapMilliseconds: settings.encounterGapMilliseconds)
        phase = nil
        statusText = imported.error
        let job = settings.transcriptionChoice
        let backend = settings.autoSummarize ? settings.summaryBackend : nil
        Task { await library.processPendingTranscriptions(job: job, summaryBackend: backend) }
        return imported
    }

    /// Only used for background syncs. Permission was asked after the first good sync; without it nothing is shown.
    private func notify(_ title: String, body: String) {
        Task { _ = await NotificationService.shared.post(title: title, body: body) }
    }
}
