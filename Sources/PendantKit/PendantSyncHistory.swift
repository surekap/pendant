import Foundation

/// The pendant reports capacity, not which indices were erased. Only report a
/// measured net reduction from a fresh status on the same connection.
struct PendantStorageCheck: Codable, Equatable, Sendable {
    var requestedThrough: UInt32?
    var requestedCount = 0
    var usedBefore: Int?
    var usedAfter: Int?
    var skippedReason: String?
    var writeCompleted = false
    /// The first page that is not on this Mac, when that lowered the limit or left nothing to free. Nil in older reports.
    var firstMissingPage: Int?

    /// Nothing was freed, and the oldest page on the pendant is missing here.
    var oldestPageMissing: Bool { requestedThrough == nil && firstMissingPage != nil }

    mutating func observe(_ sample: (time: Double, total: Int, used: Int), after request: Double, capacity: Int?) {
        guard writeCompleted, sample.time > request, sample.total == capacity else { return }
        usedAfter = sample.used
    }

    var reduction: Int? {
        guard writeCompleted, let usedBefore, let usedAfter, usedAfter < usedBefore else { return nil }
        return usedBefore - usedAfter
    }

    var message: String {
        guard let firstMissingPage, !cleanupText.isEmpty else { return cleanupText }
        return cleanupText + " Page \(firstMissingPage) is not on this Mac, so it and every later page stay on the Pendant."
    }

    private var cleanupText: String {
        if let skippedReason { return "Cleanup skipped: \(skippedReason)." }
        guard requestedThrough != nil else { return "" }
        if let reduction {
            return "Pendant reports \(reduction) fewer pages in use (\(requestedCount) pages submitted for cleanup)."
        }
        return "Cleanup unconfirmed: \(writeCompleted ? "no measured drop in pages used" : "write not confirmed")."
    }
}

/// Index overlap is diagnostic only. Flash indices may be reused, so the ledger
/// still decides whether bytes are duplicates, and `StoredPageAckTracker.freeing(within:)` alone gates cleanup.
struct PendantSyncReport: Codable, Sendable {
    let device: UUID
    let started: Date
    var duration: TimeInterval = 0
    var finish = "disconnected"
    var target: Int?
    var oldestFlashPage: Int?
    var newestFlashPage: Int?
    var verifiedLivePages: Int?
    var outstandingPage: Int?
    var received = 0
    var newlyStored = 0
    var flagged = 0
    var failures = 0
    /// Pages the pendant held when the read began that did not arrive or could not be saved. Nil when it did not say
    /// which pages it held, when no batch was read, and in reports from before this field existed.
    var missing: Int?
    /// Pages that were saved but could not be read as a page. Nil in older reports.
    var savedUnread: Int?
    var pagesPerSecond: Double?
    var averageIngestMilliseconds: Double?
    var readableIndices = IndexSet()
    var unreadableIndices = IndexSet()
    var previouslyRead = IndexSet()
    var previouslyFlagged = IndexSet()
    var flaggedAfterRead = IndexSet()
    var storage = PendantStorageCheck()
    var windows: [Window] = []

    struct Window: Codable, Sendable {
        let startSecond: Int
        var readable = 0
        var flagged = 0
        var ingestMilliseconds = 0.0
    }

    mutating func note(index: UInt64, elapsed: TimeInterval, ingestDelay: TimeInterval?) {
        let start = max(0, Int(elapsed)) / 10 * 10
        if windows.last?.startSecond != start { windows.append(Window(startSecond: start)) }
        let position = windows.count - 1
        if let ingestDelay {
            windows[position].readable += 1
            windows[position].ingestMilliseconds += max(0, ingestDelay) * 1000
            if index < UInt64(Int.max) { readableIndices.insert(Int(index)) }
        } else {
            windows[position].flagged += 1
            if index < UInt64(Int.max) { unreadableIndices.insert(Int(index)) }
        }
    }

    /// Shown after a sync, so only what went wrong. The numbers are in sync-history.json.
    var summary: String {
        failures > 0 ? "\(failures) pages failed to save." : ""
    }
}

actor PendantSyncHistory {
    let file: URL
    init(root: URL) { file = root.appendingPathComponent("sync-history.json") }

    func append(_ report: PendantSyncReport) throws -> PendantSyncReport {
        var history: [PendantSyncReport] = []
        if FileManager.default.fileExists(atPath: file.path) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            history = try decoder.decode([PendantSyncReport].self, from: Data(contentsOf: file))
        }
        var entry = report
        for prior in history where prior.device == entry.device {
            entry.previouslyRead.formUnion(prior.readableIndices.intersection(entry.readableIndices))
            entry.flaggedAfterRead.formUnion(prior.readableIndices.intersection(entry.unreadableIndices))
            entry.previouslyFlagged.formUnion(prior.unreadableIndices.intersection(entry.unreadableIndices))
        }
        history.append(entry)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(Array(history.suffix(100))).write(to: file, options: .atomic)
        return entry
    }
}
