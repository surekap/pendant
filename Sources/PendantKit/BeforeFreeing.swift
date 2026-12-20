import Foundation

/// The last decision before the Pendant is told to free pages. The client sends the delete command only for `.free`.
enum BeforeFreeing {
    static let interrupted = "sync interrupted"
    static let turnedOff = "freeing was turned off during the sync"
    static let clashWaits = "two different pages have the same number. Nothing is erased until a person looks at the pages in the folder RawPageVault/conflicting-pages of the library and moves them out of it"
    static let clashUnknown = "the folder RawPageVault/conflicting-pages of the library could not be read, and it can hold a page that waits for a person"
    static let notOnDisk = "the stored pages could not be written to the disk"

    /// Chooses the limit, puts the stored pages on the disk, and then asks everything again: the flush takes time. Only
    /// the pages chosen before it are on the disk for certain, and what arrived since, a lost link or the switch in
    /// Settings can forbid freeing them.
    /// `pagesWait` looks at the disk (`PendantPageLedger.hasConflictingPages`), so a clash also counts in later syncs and
    /// after a restart, when the tracker of the new read knows nothing of it.
    @MainActor
    static func decide(
        coverage: PageCoverage, tracker: () -> StoredPageAckTracker, isConnected: () -> Bool, isWanted: () -> Bool,
        pagesWait: () throws -> Bool,
        flush: () async throws -> Void
    ) async -> PageFreeing {
        guard isConnected() else { return .skip(reason: interrupted) }
        if let reason = clash(pagesWait) { return .skip(reason: reason, firstMissing: coverage.missingOldestPage) }
        let chosen = tracker().freeing(within: coverage)
        guard case .free(let upper, _, _) = chosen else { return chosen }
        do { try await flush() } catch { return .skip(reason: notOnDisk) }
        guard isConnected() else { return .skip(reason: interrupted) }
        guard isWanted() else { return .skip(reason: turnedOff) }
        if let reason = clash(pagesWait) { return .skip(reason: reason) }
        if let reason = tracker().objection(to: upper, within: coverage) { return .skip(reason: reason) }
        return chosen
    }

    private static func clash(_ pagesWait: () throws -> Bool) -> String? {
        do { return try pagesWait() ? clashWaits : nil } catch { return clashUnknown }
    }
}
