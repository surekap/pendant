import Foundation

/// How one run of `PendantClient.syncStoredPages` ended, and what that means for the next one.
/// Pure, so the decisions about success, problem text and delay can be tested without Bluetooth.
public struct SyncOutcome: Equatable, Sendable {
    public enum Finish: Equatable, Sendable {
        /// Every page the pendant held arrived (as many as it held, when it did not say which).
        case caughtUp
        /// No page arrived for a while.
        case idle
        /// Every page was already stored and checked on this Mac, so none were read again.
        case verifiedLive
        /// The time limit (see `PendantSyncGate`) ended the read before the backlog was done.
        case timedOut
        /// The link was lost, the task was cancelled, or the pendant never answered.
        case interrupted

        /// `reportFinish` is the word in the sync report. Anything but a normal end is an interruption.
        public init(reportFinish: String) {
            switch reportFinish {
            case "caughtUp": self = .caughtUp
            case "verifiedLive": self = .verifiedLive
            case "timedOut": self = .timedOut
            case "idle": self = .idle
            default: self = .interrupted
            }
        }
    }

    public var finish: Finish
    /// Pages the pendant sent during this sync, including ones it flagged as unreadable.
    public var received: Int
    /// Pages the pendant said it held when the sync began. Nil when it held none, or never said.
    public var target: Int?
    /// Pages that arrived but could not be saved.
    public var failures: Int
    /// Pages the pendant held when the sync began that this Mac did not get. 0 when the pendant did not say which
    /// pages it held.
    public var missing: Int
    /// Encrypted pages. They stay on the pendant.
    public var encrypted: Int
    /// How many pages the pendant reported fewer in use after the cleanup.
    public var freedPages: Int
    public var freeingEnabled: Bool
    /// A page at or after the end of what the pendant held arrived. Nil when the pendant did not say which pages it held.
    public var reachedEnd: Bool?
    /// Nothing could be freed, and the oldest page on the pendant is missing here.
    public var oldestPageMissing: Bool
    /// Pages that are saved as they came, but could not be read as a page. They do not stop freeing.
    public var unreadable: Int
    /// Pages that the pendant freed while the read went on (checkpoints).
    public var freedDuringRead: Int

    public init(finish: Finish, received: Int, target: Int?, failures: Int, missing: Int, encrypted: Int,
                freedPages: Int, freeingEnabled: Bool, reachedEnd: Bool?, oldestPageMissing: Bool, unreadable: Int = 0, freedDuringRead: Int = 0) {
        self.unreadable = unreadable
        self.freedDuringRead = freedDuringRead
        self.finish = finish
        self.received = received
        self.target = target
        self.failures = failures
        self.missing = missing
        self.encrypted = encrypted
        self.freedPages = freedPages
        self.freeingEnabled = freeingEnabled
        self.reachedEnd = reachedEnd
        self.oldestPageMissing = oldestPageMissing
    }

    /// Everything the client knows when a read ends. `SyncOutcome.init(_:)` is the only place that turns it into an outcome.
    public init(_ end: SyncReadEnd) {
        var finish = Finish(reportFinish: end.reportFinish)
        if end.batchNeeded && !end.batchRan {
            // The pendant still had pages to read, and the link dropped (or the task ended) before the read began.
            finish = .interrupted
        } else if finish == .idle && !end.statusArrived {
            // Quiet is only "done" when the pendant has said how many pages it holds. Without a status of this sync
            // nobody knows, also when some pages arrived.
            finish = .interrupted
        }
        self.init(
            finish: finish,
            received: end.pagesReceived,
            // A batch has its own target, which is nil when the pendant held no pages. The plan's count is only for
            // a sync that read no batch.
            target: end.batchRan ? end.batchTarget : end.planTarget,
            failures: end.failures,
            // Every page of a verified plan is on this Mac.
            missing: finish == .verifiedLive ? 0 : end.missing,
            encrypted: end.encrypted,
            freedPages: end.freedPages,
            freeingEnabled: end.freeingEnabled,
            reachedEnd: end.reachedEnd,
            oldestPageMissing: end.oldestPageMissing,
            unreadable: end.unreadable,
            freedDuringRead: end.freedDuringRead
        )
    }

    /// The whole backlog was copied and nothing went wrong.
    public var succeeded: Bool {
        guard failures == 0, missing == 0, encrypted == 0 else { return false }
        switch finish {
        case .caughtUp, .verifiedLive: return true
        case .idle: return countReached
        case .timedOut, .interrupted: return false
        }
    }

    /// The read got to the end of what the pendant held, and every page that arrived was saved. Pages can still be
    /// missing or encrypted: a page that is lost for good must not look like a sync that never ran.
    /// After a checkpoint, the pendant may stop its backlog and send only a new page, which is after the end. So a read that
    /// freed pages and misses others is not complete. The next one begins later. When a page is really lost, it becomes the
    /// oldest one, nothing is freed during that read, and it counts as complete.
    public var completedRead: Bool {
        guard failures == 0, missing == 0 || freedDuringRead == 0 else { return false }
        switch finish {
        case .caughtUp, .verifiedLive: return true
        case .idle: return reachedEnd ?? countReached
        case .timedOut, .interrupted: return false
        }
    }

    /// With no target, the pendant held nothing.
    private var countReached: Bool { target.map { received >= $0 } ?? true }

    /// One line for the person, or nil when nothing needs saying. Failures first, then missing, then
    /// encrypted, then backlog. The number of unreadable pages always follows.
    public var problem: String? {
        var unread: String?
        if unreadable > 0 {
            unread = unreadable == 1 ? "1 page is saved but could not be read." : "\(unreadable) pages are saved but could not be read."
        }
        let parts = [readProblem, unread].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    private var readProblem: String? {
        if failures > 0 {
            return failures == 1 ? "1 page could not be saved." : "\(failures) pages could not be saved."
        }
        // A read that was cut short has not asked for the rest yet, so its missing pages say nothing.
        if missing > 0, finish != .timedOut, finish != .interrupted {
            let text = missing == 1
                ? "1 page did not arrive. It stays on the Pendant."
                : "\(missing) pages did not arrive. They stay on the Pendant."
            return freeingEnabled && oldestPageMissing ? text + " Storage cannot be freed." : text
        }
        if encrypted > 0 {
            return encrypted == 1
                ? "1 page is encrypted and stays on the Pendant."
                : "\(encrypted) pages are encrypted and stay on the Pendant."
        }
        switch finish {
        case .idle where received == 0 && target != nil:
            return "The Pendant did not send its recordings."
        case .timedOut where !freeingEnabled:
            return "The Pendant sent its pages too slowly, so the end was not reached. They stay on the Pendant. The next sync reads them again."
        case .timedOut where freedPages == 0:
            return "The backlog cannot finish, because no Pendant storage was freed."
        default:
            return nil
        }
    }

    /// Seconds until the next automatic sync. Zero only when this sync ran out of time but freed room: the next one
    /// then starts at a later page. Without freed room it starts at the same page again, so it waits as usual; the time
    /// limit is long enough for the whole backlog at a normal speed.
    public var nextDelay: TimeInterval {
        finish == .timedOut && freeingEnabled && freedPages > 0 ? 0 : SyncSchedule.regularDelay
    }
}

/// The facts at the end of one read from the pendant.
public struct SyncReadEnd: Equatable, Sendable {
    /// The word in the sync report: caughtUp, idle, timedOut, verifiedLive, disconnected or cancelled.
    public var reportFinish: String
    /// True when the pendant still had pages to read: no verified plan, or a plan with an outstanding page.
    public var batchNeeded: Bool
    /// True when that read began.
    public var batchRan: Bool
    /// What the pendant said it held when the batch began; nil when it held none or never said.
    public var batchTarget: Int?
    /// The number of verified pages in the plan, if there was one.
    public var planTarget: Int?
    /// Pages that arrived, including ones the pendant flagged as unreadable.
    public var pagesReceived: Int
    /// A status with the pages in use arrived after this sync began.
    public var statusArrived: Bool
    public var failures: Int
    /// Pages of the known range that the coverage does not hold; 0 when no range is known or no batch was read.
    public var missing: Int
    public var encrypted: Int
    public var freedPages: Int
    public var freeingEnabled: Bool
    /// `PageCoverage.hasReachedEnd`, or nil when no range is known or no batch was read.
    public var reachedEnd: Bool?
    /// `PendantStorageCheck.oldestPageMissing` of this sync's cleanup.
    public var oldestPageMissing: Bool
    public var unreadable: Int
    public var freedDuringRead: Int

    public init(reportFinish: String, batchNeeded: Bool, batchRan: Bool, batchTarget: Int?, planTarget: Int?,
                pagesReceived: Int, statusArrived: Bool, failures: Int, missing: Int, encrypted: Int,
                freedPages: Int, freeingEnabled: Bool, reachedEnd: Bool?, oldestPageMissing: Bool, unreadable: Int = 0, freedDuringRead: Int = 0) {
        self.unreadable = unreadable
        self.freedDuringRead = freedDuringRead
        self.reportFinish = reportFinish
        self.batchNeeded = batchNeeded
        self.batchRan = batchRan
        self.batchTarget = batchTarget
        self.planTarget = planTarget
        self.pagesReceived = pagesReceived
        self.statusArrived = statusArrived
        self.failures = failures
        self.missing = missing
        self.encrypted = encrypted
        self.freedPages = freedPages
        self.freeingEnabled = freeingEnabled
        self.reachedEnd = reachedEnd
        self.oldestPageMissing = oldestPageMissing
    }
}

public enum SyncSchedule {
    /// After the pendant becomes ready, before the first sync.
    public static let firstDelay: TimeInterval = 3
    public static let regularDelay: TimeInterval = 600
    /// When a sync could not start because another one runs, or the user is cutting conversations.
    public static let heldDelay: TimeInterval = 60
}

/// What one pass of the sync loop did. Only `completed` carries an outcome from a sync that really ran.
public enum SyncAttempt: Equatable, Sendable {
    case completed(SyncOutcome, imported: Int, importFailed: Bool, importError: String? = nil)
    /// Could not start now (another sync runs, or conversations are being cut). Try again soon.
    case held
    /// Did not run: the setting is off, the pendant is not ready, or the read gave no outcome.
    case skipped

    public var nextDelay: TimeInterval {
        switch self {
        case .completed(let outcome, _, let importFailed, _): importFailed ? SyncSchedule.regularDelay : outcome.nextDelay
        case .held: SyncSchedule.heldDelay
        case .skipped: SyncSchedule.regularDelay
        }
    }

    /// Both the read and the import into the library went well.
    public var isSuccess: Bool {
        if case .completed(let outcome, _, let importFailed, _) = self { return outcome.succeeded && !importFailed }
        return false
    }

    /// The read got to the end and the import worked. This is what "last sync" means; `isSuccess` also needs every
    /// page to be here and readable.
    public var completedReadAndImport: Bool {
        if case .completed(let outcome, _, let importFailed, _) = self { return outcome.completedRead && !importFailed }
        return false
    }

    /// The number of recordings added, for an import that finished without an error.
    public var completedImportCount: Int? {
        if case .completed(_, let imported, false, _) = self { return imported }
        return nil
    }
}
