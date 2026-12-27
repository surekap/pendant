import Foundation

/// The first page that must stay on the pendant, and why. Every later page stays too.
struct PageStop: Codable, Equatable, Sendable {
    let index: Int
    let reason: String
    /// The pendant could not read it, and there is no stored copy.
    var isUnreadable: Bool? = nil
}

struct FreeingDecision: Equatable {
    var freeing: PageFreeing
    var stop: PageStop?
}

/// The last decision before the Pendant is told to free pages. The client sends the delete command only for `.free`.
enum BeforeFreeing {
    static let interrupted = "sync interrupted"
    static let turnedOff = "freeing was turned off during the sync"
    static let clashWaits = "two different pages have the same number. Nothing is erased until a person looks at the pages in the folder RawPageVault/conflicting-pages of the library and moves them to RawPageVault/released-pages"
    static let clashUnknown = "the folder RawPageVault/conflicting-pages of the library could not be read, and it can hold a page that waits for a person"
    static let gateClosed = "this page is not yet confirmed"
    static let numbersChanged = "the Pendant did not confirm that it still holds the same pages"
    static let newestStays = "the newest page always stays on the Pendant"
    static let nothingUpToLimit = "the pages of this checkpoint are not on the Pendant any more"
    static let notOnDisk = "the stored pages could not be written to the disk"

    /// Chooses the limit, puts the stored pages on the disk, and then asks everything again: the flush takes time. Only
    /// the pages chosen before it are on the disk for certain, and what arrived since, a lost link or the switch in
    /// Settings can forbid freeing them.
    /// `pagesWait` looks at the disk (`PendantPageLedger.hasConflictingPages`), so a clash also counts in later syncs and
    /// after a restart, when the tracker of the new read knows nothing of it.
    /// The command frees every page up to an index, so the pages are judged from the oldest one on, and the first one that
    /// fails ends it. `firstBadPage` reads the files after the flush. `mayFree` is the gate of the app.
    /// `statusNow` asks the pendant again just before the command: the command goes by number, so the numbers must still
    /// belong to the pages that were read. With `onlyThrough`, exactly the pages up to that one are freed, or none.
    /// `atMost` is the limit of a checkpoint. It only lowers the limit, and every check stays.
    @MainActor
    static func decide(
        coverage: PageCoverage, tracker: () -> StoredPageAckTracker, isConnected: () -> Bool, isWanted: () -> Bool,
        pagesWait: () throws -> Bool,
        flush: () async throws -> Void, onlyThrough: Int? = nil, atMost: Int? = nil,
        firstBadPage: (ClosedRange<Int>) async -> PageStop?, mayFree: (Int) -> Bool, statusNow: () async -> PendantDeviceStatus?
    ) async -> FreeingDecision {
        func skip(_ reason: String, firstMissing: Int? = nil, stop: PageStop? = nil) -> FreeingDecision {
            FreeingDecision(freeing: .skip(reason: reason, firstMissing: firstMissing), stop: stop)
        }
        guard isConnected() else { return skip(interrupted) }
        if let reason = clash(pagesWait) { return skip(reason, firstMissing: coverage.missingOldestPage) }
        let chosen = tracker().freeing(within: coverage)
        guard case .free(let through, _, var firstMissing) = chosen, let read = coverage.range else { return FreeingDecision(freeing: chosen) }
        var upper = Int(through)
        if let atMost, atMost < upper {
            guard atMost >= read.lowerBound else { return skip(nothingUpToLimit) }
            upper = atMost
            firstMissing = nil
        }
        if let onlyThrough {
            guard (read.lowerBound...upper).contains(onlyThrough) else {
                return skip("page \(onlyThrough) is not one of the checked pages \(read.lowerBound) to \(upper)")
            }
            upper = onlyThrough
            firstMissing = nil
        }
        do { try await flush() } catch { return skip(notOnDisk) }

        var stop = await firstBadPage(read.lowerBound...upper)
        if let refused = (read.lowerBound..<(stop?.index ?? upper + 1)).first(where: { !mayFree($0) }) {
            stop = PageStop(index: refused, reason: gateClosed)
        }
        if let stop {
            guard onlyThrough == nil, stop.index > read.lowerBound else { return skip(stop.reason, stop: stop) }
            upper = stop.index - 1
            firstMissing = nil
        }

        guard isConnected() else { return skip(interrupted) }
        let status = await statusNow()
        guard isConnected() else { return skip(interrupted) }
        // The pendant may have dropped its oldest pages itself. Any other change means that the numbers are doubtful.
        guard let held = status?.heldPages, (read.lowerBound...upper).contains(held.lowerBound), held.upperBound >= read.upperBound else {
            return skip(numbersChanged)
        }
        // With one page left, the pendant can show afterwards that it freed exactly what it was asked.
        if upper >= held.upperBound {
            guard onlyThrough == nil, held.lowerBound < held.upperBound else { return skip(newestStays) }
            upper = held.upperBound - 1
        }
        guard isWanted() else { return skip(turnedOff) }
        if let reason = clash(pagesWait) { return skip(reason) }
        guard let limit = UInt32(exactly: upper) else { return skip(numbersChanged) }
        if let reason = tracker().objection(to: limit, within: coverage) { return skip(reason) }
        guard (read.lowerBound...upper).allSatisfy(mayFree) else { return skip(gateClosed) }
        return FreeingDecision(freeing: .free(through: limit, pages: upper - held.lowerBound + 1, firstMissing: firstMissing), stop: stop)
    }

    private static func clash(_ pagesWait: () throws -> Bool) -> String? {
        do { return try pagesWait() ? clashWaits : nil } catch { return clashUnknown }
    }
}
