import Domain
import Foundation

/// Removes the rows that an import made too early, when nobody changed them. Their audio and text are in the recording that
/// took the pages. A row that a person changed stays, and so does each row until that recording has its new text.
public struct LateLeftovers: Sendable {
    let store: LocalLibraryStore
    let log: PhoneChangeLog

    public init(store: LocalLibraryStore, log: PhoneChangeLog) { (self.store, self.log) = (store, log) }

    public struct Result: Equatable, Sendable {
        public var removed: Set<UUID> = []
        /// Some go later, when `holder` has its new text.
        public var waits = false
    }

    /// `leftovers` must be noted in `MergedRecordings` already: a change from the iPhone then still finds its way.
    public func remove(_ leftovers: [LibraryRecording], into holder: UUID, in session: PendantLibraryExportedSession, pages: PendantLibraryPages) async -> Result {
        guard !leftovers.isEmpty else { return Result() }
        let early = await Task.detached(priority: .utility) { (try? pages.pipeline().madeTooEarly(leftovers, in: session.pageKeys)) ?? [] }.value
        guard !early.isEmpty else { return Result() }
        guard let state = await store.recording(id: holder), state.processingState == .ready else {
            // A transcription that failed is not tried again by itself, so nothing is gained by looking again soon.
            let comes = await store.recording(id: holder).map { [.captured, .processing].contains($0.processingState) && !$0.skipTranscription } ?? false
            return Result(waits: comes)
        }
        var result = Result()
        for id in early {
            guard let seen = await store.recording(id: id), let title = await log.generatedTitleIfUntouched(id) else { continue }
            // Looked at again in the same step as the delete, so that an edit that is made meanwhile is not lost.
            let gone = try? await store.delete(id: id) { $0.isVersion(of: seen.updatedAt) && $0.isAsImported(generatedTitle: title) }
            if gone == true { result.removed.insert(id) }
        }
        return result
    }
}
