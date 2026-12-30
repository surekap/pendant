import Domain
import Foundation
import PendantKit

enum QuickLanguage: Equatable, Sendable {
    case ready(String), needsDownload(String), none

    var mustDownload: Bool { if case .needsDownload = self { true } else { false } }
    var isOnlyEnglish: Bool {
        switch self {
        case .ready(let name), .needsDownload(let name): name.hasPrefix("en")
        case .none: false
        }
    }
}

/// The speech engine. The tests use another one than the app.
protocol QuickEngine: Sendable {
    func language() async -> QuickLanguage
    /// Only after a tap of the person.
    func download(_ language: String) async throws
    /// The times are seconds in the file. A cancelled task ends soon.
    func pieces(in file: URL, language: String) async throws -> [LivePiece]
}

struct QuickJob: Equatable, Sendable {
    let pages: [PendantPageIdentity]
    let end: Date
    var id: String { pages.first.map(PageName.text) ?? "" }
}

extension QuickJob {
    init(_ recording: LocalRecording) { self.init(pages: recording.pages, end: recording.end) }

    /// The pages for which the Mac has no text. Nil when this iPhone does not have all of them. This reads many files.
    init?(_ recording: LibraryRecording, in ledger: PendantPageLedger) {
        guard let span = QuickRules.waits(recording), let pages = OwnPages.read(recording, in: ledger) else { return nil }
        let through = recording.transcriptSegments.isEmpty ? nil : recording.transcribedThrough
        func isIn(_ fact: LocalRecordings.Fact) -> Bool {
            guard let time = fact.time, time.addingTimeInterval(fact.audio - 0.1) > span.start, time < span.end else { return false }
            // After a set-back, the clock alone does not tell if the Mac has the text of this page.
            guard let through, let place = QuickSound.place(ofPage: time, in: recording.clockAnchors) else { return true }
            return place + fact.audio - 0.1 > through
        }
        guard let first = pages.firstIndex(where: { isIn($0.fact) }), let last = pages.lastIndex(where: { isIn($0.fact) }),
              let end = pages[first...last].compactMap({ page in page.fact.time.map { $0.addingTimeInterval(page.fact.audio) } }).max(),
              end > span.end.addingTimeInterval(-2) else { return nil }
        self.init(pages: pages[first...last].map(\.page), end: end)
    }
}

/// Makes the drafts: one at a time, only on the screen, and a tap of the person goes first.
@MainActor
final class QuickTextMaker: ObservableObject {
    static let key = "Phone.quickTexts"
    /// A recording that still grows gets its next part after so many pages, or so long after its end.
    static let enoughPages = 20, afterTheEnd: TimeInterval = 120

    struct Working: Equatable { let id: String; var share: Double }

    @Published private(set) var texts: [QuickText] = []
    @Published private(set) var working: Working?
    /// Nil until the engine answered.
    @Published private(set) var language: QuickLanguage?
    @Published private(set) var isDownloading = false
    /// Why there is no draft, by the ID of the job.
    @Published private(set) var problems: [String: String] = [:]
    @Published private(set) var downloadProblem: String?
    /// Nil: the person was not asked yet.
    @Published private(set) var isOn: Bool?
    var note: (String) -> Void = { _ in }
    /// The live text uses the engine.
    var isHeld: () -> Bool = { false }

    private let engine: any QuickEngine
    private let settings: UserDefaults
    private let partPages: Int
    private let sound: URL
    private let isSaving: () -> Bool
    private var files: QuickTextFiles?
    private var ledger: PendantPageLedger?
    private var isActive = false
    /// What the person tapped, in order. It goes on after the app was away.
    private var asked: [QuickJob] = []
    private var automatic: QuickJob?
    private var stopped: Set<String> = []
    private var task: Task<Void, Never>?
    private var current: QuickJob?

    init(engine: any QuickEngine, settings: UserDefaults = .standard, partPages: Int = QuickPart.pages, sound: URL = Storage.quickSound,
         isSaving: @escaping () -> Bool = { ProcessInfo.processInfo.isLowPowerModeEnabled }) {
        (self.engine, self.settings, self.partPages, self.sound, self.isSaving) = (engine, settings, partPages, sound, isSaving)
    }

    /// Only after the first unlock: before that, the settings look empty.
    func open(folder: URL) {
        isOn = settings.object(forKey: Self.key) as? Bool
        let files = QuickTextFiles(folder: folder)
        self.files = files
        texts = files.load()
        try? FileManager.default.removeItem(at: sound)
    }

    func use(_ ledger: PendantPageLedger) {
        self.ledger = ledger
        startNext()
    }

    func activeChanged(_ isActive: Bool) {
        self.isActive = isActive
        guard isActive else { task?.cancel(); return }
        problems = [:] // one more try each time the person opens the app
        Task { await checkLanguage() }
    }

    /// `isHeld` changed. A draft that was stopped goes on later: its finished parts are saved.
    func holdChanged() { if isHeld() { task?.cancel() } else { startNext() } }

    private func checkLanguage() async {
        language = await engine.language()
        startNext()
    }

    // MARK: The person

    /// A draft can be made now, also when it must wait for another one.
    var canMake: Bool { if case .ready = language { isOn == true } else { false } }
    /// Low Power Mode.
    var mustWait: Bool { isSaving() }
    func isDone(_ job: QuickJob) -> Bool { texts.contains { $0.id == job.id && $0.pages.starts(with: job.pages) } }
    func isWaiting(_ id: String) -> Bool { working?.id != id && asked.contains { $0.id == id } }

    func turnOn() async {
        set(isOn: true)
        guard language?.mustDownload == true, !isDownloading else { return startNext() }
        await download()
    }

    /// Only the language file: the live text needs it too, also when the person wants no drafts.
    func download() async {
        guard case .needsDownload(let name) = language, !isDownloading else { return }
        (isDownloading, downloadProblem) = (true, nil)
        do {
            try await engine.download(name)
            note("draft language came: \(name)")
        } catch {
            note("draft language did not come: \(ErrorKind.name(error))")
            downloadProblem = "The language file did not come. Look at the internet connection and the free space."
        }
        isDownloading = false
        await checkLanguage()
    }

    func turnOff() {
        set(isOn: false)
        (asked, automatic) = ([], nil)
        task?.cancel()
    }

    private func set(isOn: Bool) {
        self.isOn = isOn
        settings.set(isOn, forKey: Self.key)
    }

    func make(_ job: QuickJob) {
        guard canMake, !job.pages.isEmpty else { return }
        problems[job.id] = nil
        stopped.remove(job.id)
        asked.removeAll { $0.id == job.id }
        asked.append(job)
        if let current, !asked.contains(where: { $0.id == current.id }) { task?.cancel() }
        startNext()
    }

    func stop() {
        guard let current else { return }
        stopped.insert(current.id)
        forget(current.id)
    }

    // MARK: By itself

    /// `newest`: the newest recording, when it waits for the text of the Mac.
    func look(newest: QuickJob?, isCopying: Bool, now: Date = .now) {
        automatic = nil
        guard isOn == true, !isCopying, !isSaving(), let newest, !stopped.contains(newest.id), problems[newest.id] == nil else { return }
        if let text = texts.first(where: { $0.id == newest.id }), newest.pages.starts(with: text.pages),
           newest.pages.count - text.pages.count < Self.enoughPages, now.timeIntervalSince(newest.end) < Self.afterTheEnd { return }
        automatic = newest
        startNext()
    }

    private func startNext() {
        guard isActive, !isHeld(), task == nil, let ledger, case .ready(let language) = language, isOn == true else { return }
        guard let job = asked.first ?? automatic, QuickPart.next(texts.first { $0.id == job.id }, all: job.pages, times: [:]) != nil else {
            if !asked.isEmpty { asked.removeFirst(); startNext() }
            return
        }
        current = job
        working = Working(id: job.id, share: 0)
        task = Task {
            await run(job, ledger, language)
            (task, current, working) = (nil, nil, nil)
            startNext()
        }
    }

    private func run(_ job: QuickJob, _ ledger: PendantPageLedger, _ language: String) async {
        let begin = Date.now
        do {
            while let made = try await part(of: job, ledger, language) {
                try Task.checkCancellation()
                try set(QuickRules.adding(made, to: texts))
                working?.share = Double(made.pages.count) / Double(job.pages.count)
            }
            let lines = texts.first { $0.id == job.id }?.lines.count ?? 0
            note("draft made pages=\(job.pages.count) lines=\(lines) language=\(language) seconds=\(Int(-begin.timeIntervalSinceNow))")
            forget(job.id)
        } catch where error is CancellationError || Task.isCancelled {
            note("draft stopped")
        } catch {
            note("draft not made: \(ErrorKind.name(error))")
            problems[job.id] = error is PlayerProblem ? "The iPhone has not enough free space for a draft." : "The draft could not be made."
            forget(job.id)
        }
    }

    /// The next part, together with the lines that stay. Nil when all is done.
    private func part(of job: QuickJob, _ ledger: PendantPageLedger, _ language: String) async throws -> QuickText? {
        let (engine, sound, partPages) = (engine, sound, partPages), text = texts.first { $0.id == job.id }
        let work = Task.detached(priority: .utility) { () -> QuickText? in
            // A line is 30 seconds at most, so the last 60 pages have the start of the last one.
            let last = Array((text?.pages ?? []).suffix(60))
            let times = Dictionary(zip(last, try LocalRecordings.facts(of: last, in: ledger)).compactMap { page, fact in fact.time.map { (page, $0) } }, uniquingKeysWith: { old, _ in old })
            guard let next = QuickPart.next(text, all: job.pages, times: times) else { return nil }
            let through = min(next.from + partPages, job.pages.count)
            defer { try? FileManager.default.removeItem(at: sound) }
            let part = try QuickSound.make(Array(job.pages[next.from..<through]), from: ledger, in: sound, free: FreeDisk.bytes(at: Storage.library))
            try Task.checkCancellation()
            let pauses = try QuickLines.pauses(in: part.file)
            let pieces = try await engine.pieces(in: part.file, language: language)
            try Task.checkCancellation()
            let lines = QuickLines.make(pieces, pauses: pauses, anchors: part.anchors, skip: next.skip)
            let end = part.anchors.last.map { $0.wallTime.addingTimeInterval(part.seconds - $0.audioOffset) }
            let old = next.from == 0 ? nil : text?.span, new = QuickRules.clock(of: part.anchors, seconds: part.seconds)
            return QuickText(id: job.id, pages: Array(job.pages[..<through]), start: [old?.start, new?.start].compactMap { $0 }.min() ?? job.end,
                             through: end ?? text?.through ?? job.end, language: language, madeAt: .now, lines: next.keep + lines,
                             latest: [old?.end, new?.end].compactMap { $0 }.max())
        }
        return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }

    /// It is not made any more, and not begun again by itself.
    private func forget(_ id: String) {
        asked.removeAll { $0.id == id }
        if automatic?.id == id { automatic = nil }
        if current?.id == id { task?.cancel() }
    }

    // MARK: Which drafts stay

    private func set(_ new: [QuickText]) throws {
        guard let files else { return }
        for text in new where !texts.contains(text) { try files.save(text) }
        for old in texts where !new.contains(where: { $0.id == old.id }) {
            files.remove(old.id)
            forget(old.id)
        }
        texts = new
    }

    private func keep(_ new: [QuickText]) {
        guard new != texts else { return }
        do { try set(new) } catch { note("the drafts could not be written: \(ErrorKind.name(error))") }
    }

    /// The person deleted the recording with this sound.
    func remove(_ span: DateInterval) {
        if let current, texts.first(where: { $0.id == current.id }).map({ $0.span.intersects(span) }) ?? false { forget(current.id) }
        keep(QuickRules.removing(span, from: texts))
    }

    /// The live text until now, and at its end. It shows in the row of its recording like a draft.
    func keep(live: QuickText) { keep(live.lines.isEmpty ? texts.filter { $0.id != live.id } : QuickRules.adding(live, to: texts)) }

    /// After a new library of the Mac.
    func clean(recordings: [LibraryRecording], imported: [String: Int]) { keep(QuickRules.cleaned(texts, recordings: recordings, imported: imported)) }
}
