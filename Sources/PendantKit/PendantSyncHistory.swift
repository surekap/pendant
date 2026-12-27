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

    /// The oldest page on the pendant, from its status before and after the command. Nil in older reports.
    var oldestBefore: Int?
    var oldestAfter: Int?
    /// The first page that was kept because of its file or the gate. Nil in older reports.
    var stop: PageStop?

    /// What the pendant did with the command. Nil when none went out, and in older reports.
    var outcome: FreeingOutcome?
    /// What an earlier command did, when its result was not known before this check. Nil when there was none.
    var earlierOutcome: FreeingOutcome?
    var sawWrongResult: Bool { outcome == .wrong || earlierOutcome == .wrong }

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
        if let requestedThrough, outcome == .wrong {
            return "The Pendant did not do what it was asked, which was to free \(requestedCount) pages up to page \(requestedThrough). Freeing has stopped."
        }
        if requestedThrough != nil, outcome == .unknown {
            return cleanupText + " The result is not known, so nothing more is freed until the Pendant confirms it."
        }
        if let stop, requestedThrough != nil {
            return cleanupText + " Page \(stop.index) and every later page stay on the Pendant: \(stop.reason)."
        }
        if let stop { return cleanupText + " It is page \(stop.index)." }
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

/// What `PendantClient.testFreeing` did.
public struct FreeingTestResult: Equatable, Sendable {
    public let askedThrough: Int
    /// The command was given to Bluetooth. It can have had an effect even when no drop was measured.
    public let sent: Bool
    public let oldestBefore: Int?
    public let oldestAfter: Int?
    public let usedBefore: Int?
    public let usedAfter: Int?
    /// The pendant showed that exactly the pages that were asked for are gone. Only then may freeing be turned on.
    public let wentAsAsked: Bool
    public let message: String

    /// `check` is nil when the sync ended before anything was decided; `details` then says why.
    /// `nextPagesArrived` is for a test during a read: the pendant went on sending, in order and without a gap.
    init(askedThrough: Int, check: PendantStorageCheck?, details: String, nextPagesArrived: Bool? = nil) {
        self.askedThrough = askedThrough
        sent = check?.requestedThrough != nil
        oldestBefore = check?.oldestBefore
        oldestAfter = check?.oldestAfter
        usedBefore = check?.usedBefore
        usedAfter = check?.usedAfter
        wentAsAsked = check?.outcome == .exact && nextPagesArrived != false
        func text(_ value: Int?) -> String { value.map(String.init) ?? "unknown" }
        message = if let check, check.requestedThrough != nil {
            "\(check.message) Asked up to page \(askedThrough): oldest page \(text(oldestBefore)) before, \(text(oldestAfter)) after; "
                + "pages in use \(text(usedBefore)) before, \(text(usedAfter)) after."
                + (nextPagesArrived == false ? " The next \(CheckpointRun.pagesAroundTest) pages did not arrive in order after that." : "")
        } else {
            "Nothing was freed. \(check?.message ?? details)"
        }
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
    /// Pages that the pendant freed while this read went on. Nil without checkpoints, and in older reports.
    var freedDuringRead: Int?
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

    /// What was freed during the read, and what the check at its end did.
    var cleanupText: String {
        guard let freedDuringRead, freedDuringRead > 0 else { return storage.message }
        return ["The Pendant freed \(freedDuringRead) pages during the read.", storage.message].filter { !$0.isEmpty }.joined(separator: " ")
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
