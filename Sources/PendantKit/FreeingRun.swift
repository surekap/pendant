import Foundation

/// The pages that arrived in one read, by index. Only these can be freed: older records can have the same numbers.
struct PagesOfRead: Sendable {
    struct Page: Sendable {
        let record: PendantPageRecord
        /// The hash of the bytes that the pendant sent. It is not the hash of the record when a person released a clash:
        /// then the pendant holds another page than the one that is stored under this name.
        let arrivedHash: String
    }

    private(set) var pages: [Int: Page] = [:]

    init() {}

    /// Pages that arrived live and whose files were verified.
    init(_ records: [PendantPageRecord]) {
        for record in records { pages[record.identity.pageIndex] = Page(record: record, arrivedHash: record.rawPageHash) }
    }

    /// A page with an error code can be incomplete, also when it has data. It counts as a page that the pendant could not read.
    mutating func note(_ ingestion: PendantPageIngestion) {
        guard (ingestion.storageBuffer.pageError ?? 0) == 0 else { return }
        switch ingestion.result {
        case .stored(let record), .duplicate(let record):
            pages[record.identity.pageIndex] = Page(record: record, arrivedHash: ingestion.arrivedHash)
        }
    }

    /// The pendant freed its pages up to this one.
    mutating func drop(through index: Int) { pages = pages.filter { $0.key > index } }

    /// The pendant could not read this page now, and an earlier read stored it.
    mutating func noteCopy(_ record: PendantPageRecord) {
        pages[record.identity.pageIndex] = Page(record: record, arrivedHash: record.rawPageHash)
    }
}

/// What the app asks for. Nothing here has a default value, so no part can be forgotten without an error of the compiler.
struct FreeingRequest {
    let isWanted: @MainActor () -> Bool
    let mayFree: @MainActor (PendantPageIdentity, String) -> Bool
    /// For `PendantClient.testFreeing`: exactly the pages up to this one, or none.
    let onlyThrough: Int?
    /// For a checkpoint during a read: no page after this one.
    let atMost: Int?
}

/// Why freeing cannot go on by itself.
public enum FreeingBlock: Equatable, Sendable {
    /// The pendant cannot read this page, and no earlier read stored it. It and every later page stay on the pendant.
    case unreadablePage(index: Int)
    /// The result of a delete command was wrong, or is not known. A `testFreeing` that goes as asked ends this.
    case stopped
}

/// What the status of the pendant says about a delete command.
enum FreeingOutcome: String, Codable, Sendable {
    case exact, wrong, unknown
}

/// The note on the disk that a delete command went out and was not seen to do exactly what it was asked. While it is there,
/// nothing is freed. It is written before the command, so a lost link or a killed app leaves it too.
struct FreeingStop: Sendable {
    struct Sent: Codable, Equatable {
        var outcome = FreeingOutcome.unknown
        let through: Int
        let pages: Int
        let oldest: Int
        let newest: Int
        let used: Int
        let total: Int

        /// `unknown` also when the pendant is not ready yet, so the caller can ask again.
        func judge(_ now: PendantDeviceStatus) -> FreeingOutcome {
            guard now.totalPages == total, let usedNow = now.usedPages else { return .unknown }
            if usedNow < used - pages { return .wrong }
            if let first = now.oldestFlashPage, first > through + 1 || first < oldest { return .wrong }
            guard let held = now.heldPages else { return .unknown }
            if held.upperBound < newest { return .wrong }
            return held.lowerBound == through + 1 ? .exact : .unknown
        }
    }

    let file: URL
    var disk = DiskFlush.disk

    init(folder: URL, disk: DiskFlush = .disk) {
        file = folder.appendingPathComponent("freeing-stopped.json")
        self.disk = disk
    }

    var isSet: Bool { FileManager.default.fileExists(atPath: file.path) }

    /// Nil also when the note cannot be read. `isSet` still says that it is there.
    var sent: Sent? { try? JSONDecoder().decode(Sent.self, from: Data(contentsOf: file)) }

    /// On the disk itself when it returns.
    func save(_ sent: Sent) throws {
        try JSONEncoder().encode(sent).write(to: file, options: .atomic)
        try disk.writeOut(file)
        try disk.writeOut(file.deletingLastPathComponent())
    }

    func clear() { try? FileManager.default.removeItem(at: file) }
}

/// One connection to the pendant. A fake one takes its place in the tests.
@MainActor
protocol FreeingLink {
    /// The connection is still the one of the read, and the sync was not cancelled.
    var isOpen: Bool { get }
    /// Every message was written, and the pendant confirmed that.
    var isWritten: Bool { get }
    /// The latest status that names the storage, and when it arrived.
    var status: (time: Double, status: PendantDeviceStatus)? { get }
    func askStatus() -> Bool
    /// False when nothing was given to Bluetooth.
    func sendDelete(through index: UInt32) -> Bool
}

/// Frees pages after a read: decides, notes it on the disk, sends the command, and looks at what the pendant did.
/// The only user of the delete command.
@MainActor
struct FreeingRun {
    static let stopped = "the Pendant did not confirm that it freed exactly what it was asked before, so freeing has stopped"
    static let notNoted = "the note about the command could not be written to the disk"

    let link: any FreeingLink
    let vault: PendantPageIngestor
    let stop: FreeingStop
    let coverage: PageCoverage
    let pages: PagesOfRead
    let tracker: () -> StoredPageAckTracker
    let request: FreeingRequest
    var statusWait: TimeInterval = 5
    var resultWait: TimeInterval = 10

    func run() async -> PendantStorageCheck {
        var check = PendantStorageCheck()
        // A test may go on after a stop. Its command replaces the note, so the result of the earlier one is looked at first.
        check.earlierOutcome = stop.isSet ? await settle() : nil
        if request.onlyThrough == nil, stop.isSet {
            check.skippedReason = Self.stopped
            return check
        }
        let pages = pages.pages
        let decision = await BeforeFreeing.decide(
            coverage: coverage, tracker: tracker, isConnected: { link.isOpen }, isWanted: request.isWanted,
            pagesWait: { try vault.hasConflictingPages() }, flush: { try await vault.flush() },
            onlyThrough: request.onlyThrough, atMost: request.atMost,
            firstBadPage: { await vault.firstBadPage(in: $0, pages: pages) },
            mayFree: { pages[$0].map { vault.holds($0.record) && request.mayFree($0.record.identity, $0.arrivedHash) } ?? false },
            statusNow: { await freshStatus() }
        )
        check.stop = decision.stop
        guard case .free(let upper, let count, let firstMissing) = decision.freeing else {
            if case .skip(let reason, let missing) = decision.freeing { (check.skippedReason, check.firstMissingPage) = (reason, missing) }
            return check
        }
        guard let before = link.status?.status, let held = before.heldPages, let used = before.usedPages, let total = before.totalPages else {
            check.skippedReason = BeforeFreeing.numbersChanged
            return check
        }
        check.usedBefore = used
        check.oldestBefore = held.lowerBound
        check.firstMissingPage = firstMissing

        var sent = FreeingStop.Sent(through: Int(upper), pages: count, oldest: held.lowerBound, newest: held.upperBound, used: used, total: total)
        let earlier = stop.sent, wasSet = stop.isSet
        do { try stop.save(sent) } catch {
            check.skippedReason = Self.notNoted
            return check
        }
        guard link.sendDelete(through: upper) else {
            if !wasSet { stop.clear() } else if let earlier { try? stop.save(earlier) }
            check.skippedReason = BeforeFreeing.interrupted
            return check
        }
        check.requestedThrough = upper
        check.requestedCount = count

        // A write response says nothing about the flash, and the pendant may need a while, so its status is asked each second.
        let deadline = now + resultWait
        var writtenAt: Double?, lastAsked = 0.0, outcome = FreeingOutcome.unknown
        while link.isOpen, now < deadline, outcome == .unknown {
            if let writtenAt {
                if let latest = link.status, latest.time > writtenAt {
                    check.usedAfter = latest.status.usedPages
                    check.oldestAfter = latest.status.oldestFlashPage
                    outcome = sent.judge(latest.status)
                    if outcome != .unknown { break }
                }
                if now - lastAsked >= 1 {
                    lastAsked = now
                    _ = link.askStatus()
                }
            } else if link.isWritten {
                check.writeCompleted = true
                (writtenAt, lastAsked) = (now, now)
                _ = link.askStatus()
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        check.outcome = outcome
        switch outcome {
        case .exact: stop.clear()
        case .wrong:
            sent.outcome = .wrong
            try? stop.save(sent) // the note is there already: if this fails, it still stops
        case .unknown: break
        }
        return check
    }

    /// What an earlier command did, and `exact` when there is no note about one. The link can be lost before the result is
    /// seen. The pendant can still show that it did exactly what it was asked, and then the note goes. A wrong result is
    /// written into the note. It sends no command.
    func settle() async -> FreeingOutcome {
        guard stop.isSet else { return .exact }
        guard var sent = stop.sent else { return .unknown }
        guard sent.outcome == .unknown else { return sent.outcome }
        guard let now = await freshStatus() else { return .unknown }
        let outcome = sent.judge(now)
        switch outcome {
        case .exact: stop.clear()
        case .wrong:
            sent.outcome = .wrong
            try? stop.save(sent) // the note is there already: if this fails, it still stops
        case .unknown: break
        }
        return outcome
    }

    private var now: Double { ProcessInfo.processInfo.systemUptime }

    /// A status that arrives after this call. Nil when none comes.
    private func freshStatus() async -> PendantDeviceStatus? {
        let asked = now
        guard link.askStatus() else { return nil }
        while link.isOpen, now - asked < statusWait {
            if let latest = link.status, latest.time > asked { return latest.status }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return nil
    }
}
