import Combine
import Domain
import Foundation
import PendantKit

extension Storage {
    /// The checks and the draft texts of the glasses recordings. They can be made again.
    static let clipTexts = notes.appendingPathComponent("glasses-texts", isDirectory: true)
    static let clipSound = FileManager.default.temporaryDirectory.appendingPathComponent("clip-sound", isDirectory: true)
}

/// Two makers of drafts use one speech engine, one after the other. The live text goes first: both stop for it.
actor TurnEngine: QuickEngine {
    private let engine: any QuickEngine
    private var last: Task<Void, Never>?

    init(_ engine: any QuickEngine) { self.engine = engine }

    /// Waits until no draft uses the engine. The live text has its own way to it.
    func idle() async { await last?.value }

    nonisolated func language() async -> QuickLanguage { await engine.language() }
    nonisolated func download(_ language: String) async throws { try await engine.download(language) }

    func pieces(in file: URL, language: String) async throws -> [LivePiece] {
        let work = Task { [engine, last] in
            await last?.value
            try Task.checkCancellation()
            return try await engine.pieces(in: file, language: language)
        }
        last = Task { _ = await work.result }
        return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }
}

/// What this iPhone knows of one glasses recording (a clip): the check of its sound, and its draft text. The sound itself
/// is only in `SoundPartStore`, and nothing here changes it.
struct ClipNote: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    /// Seconds of the sound. A note about other sound is of no use.
    let audio: TimeInterval
    var check: SoundCheck?
    /// A check that is not finished. A long recording needs more time than one look at the app.
    var begun: Begun?
    var lines: [QuickText.Line] = []
    /// The part file with which the draft goes on, and the words there that a line already has.
    var next = 0
    var skip: Date?
    var isDone = false

    struct Begun: Codable, Equatable { var meter = SoundMeter(), speech: TimeInterval? = 0, next = 0 }
}

/// Why a clip has its text or not.
enum ClipStatus: Equatable {
    case done, noText, making(Double), waits, off, needsFile, fileComes, cannot, lowPower, stopped, problem(String)

    var text: String? {
        switch self {
        case .done: nil
        case .noText: "No draft text"
        case .making(let share): "Making the draft… \(Int(share * 100))%"
        case .waits: "The draft comes soon"
        case .off: "No text: drafts are off"
        case .needsFile: "No text: the language file is missing"
        case .fileComes: "The language file is coming"
        case .cannot: "This iPhone cannot make drafts"
        case .lowPower: "No text: Low Power Mode is on"
        case .stopped: "The draft was stopped"
        case .problem(let text): text
        }
    }
}

/// Checks the sound of each clip, and then makes its draft. One thing at a time, only on the screen, and not during a
/// glasses recording. The switch and the language file are those of `QuickTextMaker`. The texts are not there, because it
/// gives a draft to a Pendant recording by the clock, and a clip can have the same time.
@MainActor
final class ClipTexts: ObservableObject {
    struct Working: Equatable { let id: UUID, isText: Bool; var share: Double }

    @Published private(set) var notes: [UUID: ClipNote] = [:]
    @Published private(set) var working: Working?
    /// The live text of a clip, until its draft is there.
    @Published private var live: [UUID: [QuickText.Line]] = [:]
    @Published private var problems: [UUID: String] = [:]
    @Published private var stopped: Set<UUID> = []
    @Published private var asked: UUID?
    var note: (String) -> Void = { _ in }
    var isRecording: () -> Bool = { false }
    /// The recording that has no end yet. It can have live text.
    var running: () -> UUID? = { nil }

    private let quick: QuickTextMaker
    private let engine: any QuickEngine
    private let folder: URL, sound: URL
    private let filesAtATime: Int
    private let makeFinder: @Sendable () throws -> any SpeechFinder
    /// The newest first.
    private var clips: [SoundRecording] = []
    private var store: SoundPartStore?
    /// The classifier did not work for them since the app was opened.
    private var unchecked: Set<UUID> = []
    private var isActive = false, isLoaded = false
    private var task: Task<Void, Never>?
    private var watching: Set<AnyCancellable> = []

    /// 60 files are 5 minutes.
    init(quick: QuickTextMaker, engine: any QuickEngine, folder: URL = Storage.clipTexts, sound: URL = Storage.clipSound, filesAtATime: Int = 60,
         makeFinder: @escaping @Sendable () throws -> any SpeechFinder = { try AppleSpeechFinder() }) {
        (self.quick, self.engine, self.folder, self.sound, self.filesAtATime, self.makeFinder) = (quick, engine, folder, sound, filesAtATime, makeFinder)
        // It tells before the change, so the look comes after it.
        quick.objectWillChange.sink { [weak self] in Task { self?.lookAgain() } }.store(in: &watching)
    }

    // MARK: What the screen shows

    func check(of id: UUID) -> SoundCheck? { notes[id]?.check }
    func lines(of id: UUID) -> [QuickText.Line] { live[id] ?? notes[id]?.lines ?? [] }

    /// The live text until now. It stays with the clip until the draft is done and has words: the live text can have holes.
    /// `from`: the start of this live session. The text of an earlier session on the same clip stays.
    func keep(live new: [QuickText.Line], from start: Date, of id: UUID) {
        let lines = (live[id] ?? []).filter { $0.start < start } + new
        guard !lines.isEmpty, !hasDraft(id) else { return dropLive(id) }
        live[id] = lines
        do {
            try FileManager.default.createDirectory(at: liveFolder, withIntermediateDirectories: true)
            try JSONEncoder().encode(LiveFile(id: id, lines: lines)).write(to: liveFile(id), options: .atomic)
        } catch { note("glasses: a live text could not be written: \(ErrorKind.name(error))") }
    }

    func status(of id: UUID) -> ClipStatus {
        if let working, working.id == id, working.isText { return .making(working.share) }
        if let note = notes[id], note.isDone { return lines(of: id).isEmpty ? .noText : .done }
        if Self.isEmpty(check(of: id)), asked != id { return lines(of: id).isEmpty ? .noText : .done }
        if quick.isDownloading { return .fileComes }
        guard let language = quick.language else { return .waits }
        if language == .none { return .cannot }
        if quick.isOn != true { return .off }
        if language.mustDownload { return .needsFile }
        if let problem = problems[id] { return .problem(problem) }
        if stopped.contains(id) { return .stopped }
        return quick.mustWait && asked != id ? .lowPower : .waits
    }

    /// The engine is asked only after a tap: it could make words of nothing.
    static func isEmpty(_ check: SoundCheck?) -> Bool { check?.result == .nothing || check?.result == .clicks }

    /// `hasText`: the draft found words, so somebody spoke, also when the classifier did not hear it.
    static func text(_ check: SoundCheck?, hasText: Bool) -> String {
        switch check?.result {
        case nil: "Checking the sound"
        case .nothing: "No sound"
        case .clicks: hasText ? "Mostly clicks, some words found" : "Only clicks, no speech found"
        case .quiet: hasText ? "Speech heard, but very quiet" : "Very quiet"
        case .quietSpeech: "Speech heard, but very quiet"
        case .speech: "Speech heard"
        case .noSpeech: hasText ? "Speech heard" : "Sound, but no speech found"
        case .unknown: hasText ? "Speech heard" : "Sound, not checked for speech"
        }
    }

    /// The quiet line in the list: the result when nobody spoke, or else what happens with the draft.
    static func line(_ check: SoundCheck?, _ status: ClipStatus) -> String {
        switch status {
        case .making, .problem: return status.text ?? ""
        default: break
        }
        guard let check, [.speech, .quietSpeech, .unknown].contains(check.result), status != .noText else { return text(check, hasText: false) }
        return status.text ?? text(check, hasText: true)
    }

    /// Nil: nothing is more important than the draft, so the row shows that.
    static func line(_ check: SoundCheck?, _ status: ClipStatus, hasText: Bool, damaged: Int, isPreparing: Bool) -> String? {
        if isPreparing { return "Preparing the sound…" }
        if damaged > 0 { return "Parts that cannot be read: \(damaged)" }
        guard hasText else { return line(check, status) }
        // The engine can make words of noise.
        return check?.result == .clicks ? text(check, hasText: true) : nil
    }

    // MARK: What happens

    /// All clips that are closed, after each change. Texts of other clips are deleted.
    func take(_ clips: [SoundRecording], in store: SoundPartStore) {
        (self.clips, self.store) = (clips, store)
        if !isLoaded {
            isLoaded = true
            try? FileManager.default.removeItem(at: sound)
            load()
        }
        for note in notes.values where !clips.contains(where: { $0.id == note.id && $0.audio == note.audio }) {
            notes[note.id] = nil
            try? FileManager.default.removeItem(at: file(note.id))
        }
        for id in live.keys where id != running() && !clips.contains(where: { $0.id == id }) { dropLive(id) }
        if let working, !clips.contains(where: { $0.id == working.id }) { task?.cancel() }
        start()
    }

    func activeChanged(_ isActive: Bool) {
        self.isActive = isActive
        guard isActive else { task?.cancel(); return }
        (problems, unchecked) = ([:], []) // one more try each time the person opens the app
        start()
    }

    /// A glasses recording began or ended, or the switch for drafts changed.
    func lookAgain() {
        if isRecording() || (working?.isText == true && !quick.canMake) { task?.cancel() }
        start()
    }

    func make(_ id: UUID) {
        (asked, problems[id]) = (id, nil)
        stopped.remove(id)
        // Once more, when the first try gave nothing.
        if let note = notes[id], note.isDone, note.lines.isEmpty { notes[id]?.isDone = false; notes[id]?.next = 0 }
        start()
    }

    func stop() {
        guard let working, working.isText else { return }
        stopped.insert(working.id)
        if asked == working.id { asked = nil }
        task?.cancel()
    }

    // MARK: The work

    private enum Step { case check(SoundRecording), text(SoundRecording, language: String) }

    private func next() -> Step? {
        guard isActive, !isRecording() else { return nil }
        if let clip = clips.first(where: { check(of: $0.id) == nil && !unchecked.contains($0.id) }) { return .check(clip) }
        return nextText() ?? clips.first { check(of: $0.id)?.speech == nil && !unchecked.contains($0.id) }.map { .check($0) } // one more try
    }

    private func nextText() -> Step? {
        guard quick.canMake, case .ready(let language) = quick.language else { return nil }
        let waiting = clips.filter { notes[$0.id]?.isDone != true }
        if let clip = waiting.first(where: { $0.id == asked }) { return .text(clip, language: language) }
        guard !quick.mustWait else { return nil }
        return waiting.first { !stopped.contains($0.id) && problems[$0.id] == nil }.map { .text($0, language: language) }
    }

    private func start() {
        guard task == nil, next() != nil else { return }
        task = Task {
            while !Task.isCancelled, let step = next() { await run(step) }
            (task, working) = (nil, nil)
            start()
        }
    }

    private func run(_ step: Step) async {
        guard let store else { return }
        switch step {
        case .check(let clip):
            working = Working(id: clip.id, isText: false, share: 0)
            do {
                let (begun, isLast) = try await Self.away { [makeFinder, filesAtATime, old = notes[clip.id]?.begun ?? .init()] in try Self.check(clip.id, in: store, old, files: filesAtATime, makeFinder) }
                guard !Task.isCancelled else { return }
                guard isLast else { return keep(clip) { $0.begun = begun } }
                let check = SoundCheck(begun.meter, speech: begun.speech)
                if check.speech == nil { unchecked.insert(clip.id) }
                keep(clip) { ($0.check, $0.begun) = (check, nil) }
                note("glasses: checked \(check.numbers)")
            } catch {
                if !Task.isCancelled { unchecked.insert(clip.id) }
            }
        case .text(let clip, let language):
            let old = notes[clip.id] ?? ClipNote(id: clip.id, audio: clip.audio)
            if Self.isEmpty(old.check), asked != clip.id { return keep(clip) { $0.isDone = true } }
            if working?.id != clip.id || working?.isText != true { working = Working(id: clip.id, isText: true, share: 0) }
            do {
                let (new, share) = try await Self.away { [engine, filesAtATime, sound] in try await Self.more(old, in: store, engine, language, files: filesAtATime, sound) }
                guard !Task.isCancelled else { return }
                keep(clip) { $0 = new }
                working?.share = share
                guard new.isDone else { return }
                if asked == clip.id { asked = nil }
                note("glasses: draft made seconds=\(Int(clip.audio.rounded())) lines=\(new.lines.count) language=\(language)")
            } catch {
                guard !Task.isCancelled else { return }
                note("glasses: draft not made: \(ErrorKind.name(error))")
                if asked == clip.id { asked = nil }
                problems[clip.id] = error is PlayerProblem ? "The iPhone has not enough free space for a draft." : "The draft could not be made."
            }
        }
    }

    /// Not on the main thread, and it ends when the caller is cancelled.
    private static func away<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) async throws -> T {
        let task = Task.detached(priority: .utility, operation: work)
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    /// The next step of a check, and if it was the last one.
    private nonisolated static func check(_ id: UUID, in store: SoundPartStore, _ old: ClipNote.Begun, files count: Int, _ makeFinder: () throws -> any SpeechFinder) throws -> (ClipNote.Begun, Bool) {
        let decoder = try LiveOpusStream(), files = store.files(of: id), from = min(old.next, files.count), through = min(from + count, files.count)
        var new = old, finder = old.speech == nil ? nil : try? makeFinder()
        for file in files[from..<through] {
            try Task.checkCancellation()
            guard let part = store.part(in: file, of: id) else { continue }
            let samples = part.samples(decoder)
            new.meter.add(samples)
            do { try finder?.add(samples) } catch { finder = nil }
        }
        let speech = try? finder?.finish()
        (new.next, new.speech) = (through, speech.flatMap { more in old.speech.map { $0 + more } })
        return (new, through == files.count)
    }

    /// The next step of a draft, and how much is done.
    private nonisolated static func more(_ old: ClipNote, in store: SoundPartStore, _ engine: any QuickEngine, _ language: String, files count: Int, _ folder: URL) async throws -> (ClipNote, Double) {
        let files = store.files(of: old.id), from = min(old.next, files.count), through = min(from + count, files.count)
        let found = (from..<through).compactMap { place in store.part(in: files[place], of: old.id).map { (place: place, part: $0) } }.filter { $0.part.header.samples > 0 }
        var new = old
        (new.next, new.skip, new.isDone) = (through, nil, through == files.count)
        let share = Double(through) / Double(max(1, files.count))
        guard let end = found.last?.part.header else { return (new, share) }
        let parts = found.map(\.part), anchors = SoundPartStore.anchors(parts), file = folder.appendingPathComponent("clip.wav")
        if let free = FreeDisk.bytes(at: Storage.notes), free - SoundPartStore.exportBytes(parts.reduce(0) { $0 + $1.header.seconds }) < Glasses.leastSpaceForFiles {
            throw PlayerProblem(text: "no space")
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try SoundPartStore.write(parts, to: file)
        let pauses = try QuickLines.pauses(in: file)
        try Task.checkCancellation()
        let pieces = try await engine.pieces(in: file, language: language)
        try Task.checkCancellation()
        let lines = QuickLines.make(pieces, pauses: pauses, anchors: anchors, skip: old.skip)
        new.lines += lines
        // A line so near to the end can go on in the next step, so it is made again there.
        if !new.isDone, let last = lines.last, abs(end.start.wall.addingTimeInterval(end.seconds).timeIntervalSince(last.end)) <= QuickPart.nearTheEnd,
           let place = found.last(where: { $0.part.header.start.wall == last.page })?.place, place > from {
            new.lines.removeLast()
            (new.next, new.skip) = (place, last.start)
        }
        return (new, share)
    }

    // MARK: The files

    private struct LiveFile: Codable { let id: UUID, lines: [QuickText.Line] }
    /// Next to the notes and not in their folder: `load` deletes what is no note.
    private var liveFolder: URL { folder.appendingPathExtension("live") }
    private func liveFile(_ id: UUID) -> URL { liveFolder.appendingPathComponent("\(id.uuidString).json") }
    private func hasDraft(_ id: UUID) -> Bool { notes[id].map { $0.isDone && !$0.lines.isEmpty } ?? false }

    private func dropLive(_ id: UUID) {
        guard live.removeValue(forKey: id) != nil else { return }
        try? FileManager.default.removeItem(at: liveFile(id))
    }

    private func file(_ id: UUID) -> URL { folder.appendingPathComponent("\(id.uuidString).json") }

    /// Only when the clip is still there.
    private func keep(_ clip: SoundRecording, _ change: (inout ClipNote) -> Void) {
        guard clips.contains(where: { $0.id == clip.id && $0.audio == clip.audio }) else { return }
        var new = notes[clip.id] ?? ClipNote(id: clip.id, audio: clip.audio)
        change(&new)
        notes[clip.id] = new
        if hasDraft(clip.id) { dropLive(clip.id) }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try JSONEncoder().encode(new).write(to: file(clip.id), options: .atomic)
        } catch { note("glasses: a text could not be written: \(ErrorKind.name(error))") }
    }

    /// A file that cannot be read is deleted: it can be made again.
    private func load() {
        for file in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] {
            if let data = try? Data(contentsOf: file), let note = try? JSONDecoder().decode(ClipNote.self, from: data), file.lastPathComponent == self.file(note.id).lastPathComponent { notes[note.id] = note } else {
                try? FileManager.default.removeItem(at: file)
            }
        }
        for file in (try? FileManager.default.contentsOfDirectory(at: liveFolder, includingPropertiesForKeys: nil)) ?? [] {
            if let data = try? Data(contentsOf: file), let one = try? JSONDecoder().decode(LiveFile.self, from: data), live[one.id] == nil { live[one.id] = one.lines }
        }
    }
}
