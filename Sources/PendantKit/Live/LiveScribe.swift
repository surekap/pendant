import Domain
import Foundation

/// Takes the events of a live session in order, gives the sound to the engine, and keeps the lines: on the screen and on
/// the disk. The Mac app only shows what is here.
@MainActor
public final class LiveScribe {
    public enum Engine: Equatable, Sendable {
        case idle, writing
        /// It failed two times in this session.
        case stopped
        /// Apple's model for the chosen languages is not on this Mac.
        case noModel
    }

    /// A session whose text is deleted, because final transcripts have it.
    public struct Replaced: Equatable, Identifiable, Sendable {
        public let id: UUID
        public let start: Date
        public let recordings: [UUID]
    }

    /// One start of the engine. Its times begin at zero with its first sound.
    private struct Run {
        let id: Int
        let origin: Date
        var lines: LiveLines
        var pauses = PauseFinder()
        var reader: Task<Void, Never>?
    }

    private static let saveInterval: TimeInterval = 5

    public private(set) var session: LiveSession?
    public private(set) var state = LiveMacState.none
    public private(set) var engine = Engine.idle
    public private(set) var finished: [LiveLine] = []
    public private(set) var changing: [LiveLine] = []
    /// The sessions that ended and still have their live text, the oldest first.
    public private(set) var earlier: [LiveSession] = []
    public private(set) var replaced: [Replaced] = []
    /// The live text could not be written to the disk or deleted there.
    public private(set) var hasStoreProblem = false
    /// Runs after each change of the values above.
    public var onChange: (() -> Void)?

    private let store: LiveTextStore?
    private let transcriber: any LiveTranscriber
    private let plan: () async -> [LiveRecognizer]
    /// The lines of this session from before the present run.
    private var before: [LiveLine] = []
    private var run: Run?
    private var runs = 0
    private var failures = 0
    private var needsNewRun = false
    private var lastSave: Date?
    /// Sessions that began since the app started. The hub knows what is missing in them.
    private var known: Set<UUID> = []
    /// Where the old text ends, when this app started again in the middle of the session.
    private var lostSince: Date?
    /// Recordings that the user deleted during this session.
    private var deleted: [LibraryRecording] = []

    /// `plan` gives the recognizers whose model is on this device. Without a store, the app keeps the lines itself.
    public init(store: LiveTextStore?, transcriber: any LiveTranscriber, plan: @escaping () async -> [LiveRecognizer]) {
        (self.store, self.transcriber, self.plan) = (store, transcriber, plan)
    }

    // MARK: - The session

    public func handle(_ event: LiveEvent) async {
        switch event {
        case .began(let id, let now):
            let old = store?.sessions().first { $0.id == id }
            session = LiveSession(id: id, start: old?.start ?? now)
            lostSince = known.insert(id).inserted ? old?.lines.map(\.end).max() : nil
            (before, deleted, failures, needsNewRun, engine, lastSave) = (old?.lines ?? [], [], 0, false, .idle, nil)
            reload()
        case .audio(let samples, let date): await hear(samples, at: date)
        case .gap(let from, let to):
            guard from < to else { return }
            guard let origin = run?.origin else {
                before.append(LiveLine(start: from, end: to, text: "", isGap: true))
                break
            }
            run?.lines.gap(from.timeIntervalSince(origin)..<to.timeIntervalSince(origin))
        case .state(let new): state = new
        case .ended(let id, let now):
            guard session?.id == id else { return }
            await endRun()
            update()
            session?.end = now
            save()
            session = nil
            (before, engine) = ([], .idle)
            reload()
        }
        update()
    }

    /// Other languages, or a model that was downloaded. The text until now stays.
    public func changeLanguages() async {
        needsNewRun = true
        if engine == .stopped || engine == .noModel { engine = .idle }
        update()
    }

    /// The app may not use the engine for some time. What was heard is finished, and the next sound starts the engine again.
    public func pause() async {
        await endRun()
        if engine != .noModel { (failures, engine) = (0, .idle) }
        update()
    }

    /// The app calls this each second.
    public func tick(now: Date) {
        guard session != nil, lastSave.map({ now.timeIntervalSince($0) >= Self.saveInterval }) ?? true else { return }
        lastSave = now
        save()
    }

    private func hear(_ samples: [Float], at date: Date) async {
        guard session != nil else { return }
        if let from = lostSince, date.timeIntervalSince(from) > 1 { before.append(LiveLine(start: from, end: date, text: "", isGap: true)) }
        lostSince = nil
        if needsNewRun {
            (needsNewRun, failures, engine) = (false, 0, .idle)
            await endRun()
        }
        if run == nil, engine != .stopped, engine != .noModel { await startRun(at: date) }
        guard let origin = run?.origin else { return }
        let time = date.timeIntervalSince(origin)
        let pauses = run?.pauses.take(samples, at: time) ?? []
        for pause in pauses { run?.lines.pause(pause) }
        await transcriber.hear(samples, at: time)
    }

    private func startRun(at date: Date) async {
        let recognizers = await plan()
        guard !recognizers.isEmpty else { engine = .noModel; return }
        do {
            let pieces = try await transcriber.start(recognizers)
            runs += 1
            let id = runs
            run = Run(id: id, origin: date, lines: LiveLines(origin: date, recognizers: recognizers))
            engine = .writing
            run?.reader = Task { [weak self] in
                do {
                    for try await piece in pieces { self?.take(piece, of: id) }
                } catch { self?.failed(id) }
            }
        } catch { noteFailure() }
    }

    private func take(_ piece: LivePiece, of id: Int) {
        guard run?.id == id else { return }
        run?.lines.take(piece)
        update()
    }

    private func failed(_ id: Int) {
        guard run?.id == id else { return }
        settle()
        noteFailure()
        update()
    }

    /// The next sound starts the engine again, one time in a session.
    private func noteFailure() {
        failures += 1
        engine = failures < 2 ? .idle : .stopped
    }

    private func endRun() async {
        guard let ending = run else { return }
        await transcriber.finish()
        await ending.reader?.value
        if run?.id == ending.id { settle() }
    }

    private func settle() {
        run?.lines.finish()
        before += run?.lines.finished ?? []
        run = nil
    }

    private func update() {
        func left(_ lines: [LiveLine]) -> [LiveLine] { lines.filter { line in !deleted.contains { LiveTextStore.touches($0, line) } } }
        finished = left(before + (run?.lines.finished ?? []))
        changing = left(run?.lines.changing ?? [])
        onChange?()
    }

    // MARK: - The disk

    /// A session without words leaves nothing.
    private func save() {
        guard let store, var session else { return }
        session.lines = finished + changing
        let hasText = session.lines.contains { !$0.isGap }
        perform { if hasText { try store.save(session) } else { try store.delete(session.id) } }
    }

    private func perform(_ work: () throws -> Void) {
        do { try work(); hasStoreProblem = false } catch { hasStoreProblem = true }
    }

    private func reload() { earlier = store?.sessions().filter { $0.id != session?.id } ?? [] }

    /// At launch: the app can have ended in the middle of a session.
    public func closeOpenSessions() {
        guard let store else { return }
        for var open in store.sessions() where open.end == nil && open.id != session?.id {
            open.end = open.last
            perform { try store.save(open) }
        }
        reload()
        update()
    }

    /// After a transcript was finished, and at launch.
    public func clean(recordings: [LibraryRecording], now: Date) {
        guard let store else { return }
        let old = earlier
        perform {
            let gone = try store.clean(recordings: recordings, now: now)
            replaced += old.compactMap { session in gone[session.id].map { Replaced(id: session.id, start: session.start, recordings: $0) } }
        }
        reload()
        update()
    }

    public func deleteLines(of recordings: [LibraryRecording]) {
        if session != nil { deleted += recordings }
        perform { try store?.deleteLines(of: recordings) }
        reload()
        update()
    }

    public func delete(_ id: UUID) {
        guard id != session?.id else { return }
        perform { try store?.delete(id) }
        reload()
        update()
    }
}
