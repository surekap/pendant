import Foundation
import PendantKit

/// Says when the inbox goes into the library, and starts the text after it. The rules are in `InboxImport`.
@MainActor
final class InboxController: ObservableObject {
    private let library: LibraryController
    private let settings: AppSettingsController
    private var work: SpacedWork?
    private var nextLook: Task<Void, Never>?

    init(library: LibraryController, settings: AppSettingsController) { (self.library, self.settings) = (library, settings) }

    /// Also completes what a stop of the app interrupted.
    func start() {
        guard work == nil else { return }
        // A recording comes in several uploads. An import looks only at what changed.
        work = SpacedWork(settle: 5, interval: 30, retry: 900) { [weak self] in await self?.run() ?? true }
        Task {
            await library.finishFiles()
            request()
        }
    }

    func request() { work?.request() }

    /// False to try again later.
    @discardableResult
    func run() async -> Bool {
        guard let result = await library.importInbox() else { return false }
        nextLook?.cancel()
        // A recording with a problem is tried again later. New ones do not wait for it.
        let retry = result.failed > 0 ? Date().addingTimeInterval(900) : nil
        nextLook = [result.nextLook, retry].compactMap { $0 }.min().map { date in
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(max(1, date.timeIntervalSinceNow + 1)))
                if !Task.isCancelled { self?.request() }
            }
        }
        if !result.created.isEmpty || !result.changed.isEmpty {
            // Not awaited: the text of a long recording takes a while, and the next recording must not wait for it.
            Task { await library.processPendingTranscriptions(job: settings.transcriptionChoice, summaryBackend: settings.automaticSummaryBackend) }
        }
        return true
    }
}
