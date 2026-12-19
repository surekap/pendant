import AppKit
import Foundation
import PendantKit
@preconcurrency import UserNotifications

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
        guard phase == nil, !library.isCuttingConversations else { return .held }
        statusText = nil
        phase = .reading
        let read = await client.syncStoredPages { settings.freePendantStorageAfterSync }
        guard let outcome = read.outcome else {
            phase = nil
            return .skipped
        }
        // The pendant's pages are already in the vault, so a lost link or a cancelled loop must not stop the
        // import half way. It runs in a task of its own, which a cancelled caller cannot cancel.
        let imported = await Task { @MainActor in
            await self.importToLibrary(client: client, library: library, settings: settings, automatic: automatic, note: " " + read.details)
        }.value
        return .completed(outcome, imported: imported.count, importFailed: imported.failed)
    }

    /// Decode the vault's pages into the library without reading from the pendant first.
    func importOnly(client: PendantClient, library: LibraryController, settings: AppSettingsController) async {
        guard phase == nil else { return }
        _ = await importToLibrary(client: client, library: library, settings: settings, automatic: false, note: "")
    }

    private func importToLibrary(
        client: PendantClient, library: LibraryController, settings: AppSettingsController,
        automatic: Bool, note: String
    ) async -> (count: Int, failed: Bool) {
        phase = .importing
        defer { Task { await client.refreshStoredPageCount() } }
        let imported = await library.syncPendant(deviceName: client.connectedName ?? "Pendant", encounterGapMilliseconds: settings.encounterGapMilliseconds)
        let failed = library.errorMessage != nil
        if let error = library.errorMessage {
            statusText = error + note
        } else {
            let result = imported > 0 ? "Synced \(imported) recording(s)." : "No new recordings to sync."
            statusText = result + note
        }
        phase = nil
        if automatic, imported > 0, !NSApplication.shared.isActive {
            notify("Pendant synced", body: "\(imported) new recording(s) added to your library.")
        }
        // In a task of its own: transcribing can take an hour, and the next sync must not wait for it. The queue
        // finds recordings by itself, so it needs nothing from this call, and a second one is refused while it runs.
        let job = settings.transcriptionChoice
        let backend = settings.autoSummarize ? settings.summaryBackend : nil
        Task { await library.processPendingTranscriptions(job: job, summaryBackend: backend) }
        return (imported, failed)
    }

    /// Only used for background syncs, so the permission prompt appears the first time one finds something.
    private func notify(_ title: String, body: String) {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }
}
