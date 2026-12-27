import Foundation

/// What a sync may free, at the end of the read and during it. It is made in one place and given on as a whole.
struct ReadRequest {
    let atEnd: FreeingRequest
    /// Nil: nothing is freed while the read goes on.
    let during: CheckpointRun.Purpose?

    static func sync(freeAfterSync: @escaping @MainActor () -> Bool, mayFree: @escaping @MainActor (PendantPageIdentity, String) -> Bool,
                     checkpoints: (@MainActor () -> Bool)?) -> ReadRequest {
        ReadRequest(atEnd: FreeingRequest(isWanted: freeAfterSync, mayFree: mayFree, onlyThrough: nil, atMost: nil),
                    during: checkpoints.map { .checkpoints(allowed: $0) })
    }

    /// Frees exactly the pages up to this one at the end of the read, or none.
    static func test(through index: Int, mayFree: @escaping @MainActor (PendantPageIdentity, String) -> Bool) -> ReadRequest {
        ReadRequest(atEnd: FreeingRequest(isWanted: { true }, mayFree: mayFree, onlyThrough: index, atMost: nil), during: nil)
    }

    /// Frees exactly so many pages while the read goes on, and nothing at its end.
    static func test(duringReadPages pages: Int, mayFree: @escaping @MainActor (PendantPageIdentity, String) -> Bool) -> ReadRequest {
        ReadRequest(atEnd: FreeingRequest(isWanted: { false }, mayFree: mayFree, onlyThrough: nil, atMost: nil), during: .test(pages: pages))
    }

    /// A test during a read needs a real read, also when every page is stored already.
    var needsWholeRead: Bool { if case .test = during { true } else { false } }
}

/// The peripheral of a connection, and the state of the read that runs. They are together, so that no new connection can
/// begin without an end to the freeing of a read that still runs on the old one.
struct ConnectionRead<Peripheral> {
    private(set) var peripheral: Peripheral?
    /// It gets every page in the order of arrival. Only the start of a sync replaces it.
    var read = PendantRead()

    mutating func begin(with peripheral: Peripheral) {
        read.forbidFreeing("a new connection began")
        self.peripheral = peripheral
    }

    mutating func end() { peripheral = nil }

    mutating func startSync() { read = PendantRead() }
}

/// Waits for the end of a read, and runs the checkpoints meanwhile. The pages arrive outside of it.
@MainActor
struct ReadLoop {
    let link: any FreeingLink
    let vault: PendantPageIngestor
    let request: ReadRequest
    /// False for a read after the pages were freed already. It has no checkpoints.
    let countsForFreeing: Bool
    /// The state of the read as it is now, and the way to change it.
    let read: () -> PendantRead
    let change: ((inout PendantRead) -> Void) -> Void
    /// The time since the read began.
    let elapsed: () -> TimeInterval
    let received: () -> (pages: Int, isIdle: Bool, unhandled: Int)
    /// Gets each checkpoint, and how many pages it freed.
    let checkpointEnded: (PendantCheckpoint, Int) -> Void
    var wait: () async -> Void = { try? await Task.sleep(for: .milliseconds(250)) }
    var statusWait: TimeInterval = 5
    var resultWait: TimeInterval = 10

    /// `finish` is nil when the connection ended first.
    func run() async -> (finish: PendantSyncGate.Finish?, run: CheckpointRun?) {
        var run = countsForFreeing ? request.during.map(checkpoints) : nil
        var finish: PendantSyncGate.Finish?
        while link.isOpen, finish == nil {
            // It is waited for, so there is never a second one, and nobody judges meanwhile if the read is quiet.
            await step(&run)
            guard link.isOpen else { break }
            let now = received()
            finish = read().finish(pagesReceived: now.pages, elapsed: elapsed(), isIdle: now.isIdle, unhandled: now.unhandled)
            if finish == nil { await wait() }
        }
        run?.look()
        return (finish, run)
    }

    private func checkpoints(_ purpose: CheckpointRun.Purpose) -> CheckpointRun {
        // A test frees nothing at the end, so there the answer is no.
        CheckpointRun(link: link, vault: vault, purpose: purpose, isWanted: request.needsWholeRead ? { true } : request.atEnd.isWanted, mayFree: request.atEnd.mayFree,
                      read: read, drop: { index in change { $0.drop(through: index) } }, statusWait: statusWait, resultWait: resultWait)
    }

    private func step(_ run: inout CheckpointRun?) async {
        let began = elapsed(), freed = run?.freed ?? 0
        guard let step = await run?.step(at: began) else { return }
        let now = elapsed()
        change { $0.checkpointEnded(at: now) }
        checkpointEnded(PendantCheckpoint(step, seconds: now - began), (run?.freed ?? 0) - freed)
    }
}
