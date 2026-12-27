import Foundation

/// Frees pages while the read goes on. The client calls `step` in the loop of the read, one at a time, and pages keep
/// arriving meanwhile. `BeforeFreeing` and `FreeingRun` decide as always. The state of the read forgets the freed pages
/// only after the pendant showed the exact result, and the state itself is never replaced.
@MainActor
struct CheckpointRun {
    enum Purpose {
        /// The app can forbid them at any moment.
        case checkpoints(allowed: @MainActor () -> Bool)
        /// The first use on a real pendant: one command for exactly so many pages.
        case test(pages: Int)
    }

    enum Step {
        /// An earlier command had no clear result. This is what the pendant shows now.
        case settled(FreeingOutcome)
        case ran(PendantStorageCheck)
    }

    static let settleTries = 3
    /// So many pages must arrive before the command of a test, and so many after it.
    static let pagesAroundTest = 40
    static let tooFewPages = "the first \(pagesAroundTest) pages did not arrive in order, or the Mac did not confirm them"

    let link: any FreeingLink
    let vault: PendantPageIngestor
    let purpose: Purpose
    let isWanted: @MainActor () -> Bool
    let mayFree: @MainActor (PendantPageIdentity, String) -> Bool
    /// The state of the read as it is now.
    let read: () -> PendantRead
    let drop: (Int) -> Void
    var statusWait: TimeInterval = 5
    var resultWait: TimeInterval = 10

    /// How many pages the pendant freed in this read.
    private(set) var freed = 0
    /// What the command of the test did. Nil when none was tried.
    private(set) var testCheck: PendantStorageCheck?
    /// The result was exact, and the next pages arrived in order and without a gap.
    private(set) var testPassed = false

    private var plan = CheckpointPlan()
    private var isOver = false
    private var settled = false, tries = 0
    private var lastTry = -TimeInterval.infinity
    /// The last page that had arrived when the result of the test was known.
    private var testedAt: Int?

    init(link: any FreeingLink, vault: PendantPageIngestor, purpose: Purpose, isWanted: @escaping @MainActor () -> Bool,
         mayFree: @escaping @MainActor (PendantPageIdentity, String) -> Bool, read: @escaping () -> PendantRead, drop: @escaping (Int) -> Void,
         statusWait: TimeInterval = 5, resultWait: TimeInterval = 10) {
        (self.link, self.vault, self.purpose, self.isWanted, self.mayFree) = (link, vault, purpose, isWanted, mayFree)
        (self.read, self.drop, self.statusWait, self.resultWait) = (read, drop, statusWait, resultWait)
    }

    /// `elapsed` is the time since the read began. Nil when nothing was due: then nothing was asked and no time went by.
    mutating func step(at elapsed: TimeInterval) async -> Step? {
        guard !isOver, link.isOpen, isWanted() else { return nil }
        switch purpose {
        case .checkpoints(let allowed):
            if !settled { return await settle(at: elapsed) }
            guard allowed() else { return nil }
            return await checkpoint(at: elapsed, allowed: allowed)
        case .test(let pages):
            look()
            return await test(pages, at: elapsed)
        }
    }

    /// Without this, a connection that ends just after a command would stop the checkpoints for ever: a long read seldom
    /// reaches its end, where the result of the command is looked at again.
    private mutating func settle(at elapsed: TimeInterval) async -> Step? {
        guard vault.freeingStop.isSet else {
            settled = true
            return await step(at: elapsed)
        }
        guard elapsed - lastTry >= CheckpointPlan.pause else { return nil }
        (lastTry, tries) = (elapsed, tries + 1)
        let run = freeing(FreeingRequest(isWanted: isWanted, mayFree: mayFree, onlyThrough: nil, atMost: nil))
        let outcome = await run.settle()
        settled = outcome == .exact
        if !settled, outcome == .wrong || tries >= Self.settleTries || vault.freeingStop.sent == nil { isOver = true }
        return .settled(outcome)
    }

    private mutating func checkpoint(at elapsed: TimeInterval, allowed: @escaping @MainActor () -> Bool) async -> Step? {
        let now = read(), mayFree = mayFree, isWanted = isWanted
        let allows = gate(now)
        guard case .free(let limit, _, _) = now.tracker.freeing(within: now.coverage),
              let through = plan.next(at: elapsed, coverage: now.coverage, mayFree: { $0 <= Int(limit) && allows($0) }) else { return nil }
        let check = await freeing(FreeingRequest(isWanted: { isWanted() && allowed() }, mayFree: mayFree, onlyThrough: nil, atMost: through)).run()
        note(check)
        return .ran(check)
    }

    // MARK: The test

    private mutating func test(_ pages: Int, at elapsed: TimeInterval) async -> Step? {
        let now = read()
        guard testCheck?.requestedThrough == nil, elapsed - lastTry >= CheckpointPlan.pause, (1...Self.pagesAroundTest).contains(pages),
              let first = now.coverage.range?.lowerBound, case .free(let limit, _, _) = now.tracker.freeing(within: now.coverage) else { return nil }
        let last = first + Self.pagesAroundTest - 1
        guard Int(limit) >= last, (first...last).allSatisfy(gate(now)) else { return nil }
        lastTry = elapsed
        let check = await freeing(FreeingRequest(isWanted: isWanted, mayFree: mayFree, onlyThrough: first + pages - 1, atMost: nil)).run()
        testCheck = check
        note(check)
        if check.outcome == .exact { testedAt = read().coverage.highestArrived }
        return .ran(check)
    }

    /// Looks if the pages after the command of the test arrived. Call it also when the read is over.
    mutating func look() {
        guard !testPassed, let testedAt else { return }
        let now = read(), end = testedAt + Self.pagesAroundTest
        testPassed = now.isInOrder && now.coverage.safeLimit(end) == end
    }

    // MARK: Both

    /// A first look, so that nothing is asked in vain. `BeforeFreeing` asks again, after it looked at the files.
    private func gate(_ read: PendantRead) -> (Int) -> Bool {
        let pages = read.pages.pages, vault = vault, mayFree = mayFree
        return { index in pages[index].map { vault.holds($0.record) && mayFree($0.record.identity, $0.arrivedHash) } ?? false }
    }

    private func freeing(_ request: FreeingRequest) -> FreeingRun {
        let now = read(), read = read
        return FreeingRun(link: link, vault: vault, stop: vault.freeingStop, coverage: now.coverage, pages: now.pages,
                          tracker: { read().tracker }, request: request, statusWait: statusWait, resultWait: resultWait)
    }

    private mutating func note(_ check: PendantStorageCheck) {
        guard let through = check.requestedThrough else { return }
        guard check.outcome == .exact else { return isOver = true }
        freed += check.requestedCount
        drop(Int(through))
    }
}

/// What a checkpoint did, for the log of the app.
public struct PendantCheckpoint: Equatable, Sendable {
    /// Nil when no command was sent.
    public let through: Int?
    public let pages: Int
    /// `exact`, `wrong` or `unknown`, or why no command was sent. It is `wrong` also for an earlier command that was cut off.
    public let outcome: String
    public let seconds: TimeInterval

    init(_ step: CheckpointRun.Step, seconds: TimeInterval) {
        self.seconds = seconds
        switch step {
        case .settled(let earlier):
            (through, pages) = (nil, 0)
            outcome = switch earlier {
            case .exact: "the Pendant confirmed the earlier command"
            case .wrong: earlier.rawValue
            case .unknown: FreeingRun.stopped
            }
        case .ran(let check):
            (through, pages) = (check.requestedThrough.map(Int.init), check.requestedCount)
            outcome = check.outcome?.rawValue ?? check.skippedReason ?? "unknown"
        }
    }
}
