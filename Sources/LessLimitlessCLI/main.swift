import Domain
import Foundation
import PendantKit

// lesslimitless: read and edit the Pendant library. JSON on stdout, errors on stderr.

struct CLIError: Error { let message: String }

let usage = """
usage: lesslimitless [--library DIR] [--include-private] <command>

  search <query> [--from D] [--to D] [--source pendant|mac|imported] [--tag T] [--limit N]
  list [--from D] [--to D] [--source S] [--tag T] [--limit N]
  show <id>
  transcript <id> [--start T] [--end T]
  tasks [--state open|completed|all] [--from D] [--to D]
  day <D>
  transcribe <id>...            let the app transcribe recordings that it skips; it begins with its next queue
  edit <id> [--title S] [--notes S] [--append-notes S] [--add-tag T]... [--remove-tag T]...
  task add <recording-id> <text>
  task done|reopen|delete <task-id>
  task edit <task-id> <text>
  export                    settled Pendant text as JSON for SecondBrain (changes nothing on disk)
  export-done --at <ISO time>   record that SecondBrain imported it (ISO 8601, for example 2026-12-20T09:15:00Z)

D is YYYY-MM-DD (local time, --to inclusive). T is seconds, mm:ss or h:mm:ss. <id> may be a unique prefix.
Recordings with the tag Private are left out and cannot be changed. --include-private brings them back (not for export).
"""

// MARK: arguments

struct Arguments {
    var positional: [String] = []
    var flags: [String: [String]] = [:]

    init(_ raw: [String]) throws {
        var index = 0
        while index < raw.count {
            let item = raw[index]
            if item.hasPrefix("--") {
                guard index + 1 < raw.count else { throw CLIError(message: "\(item) needs a value") }
                flags[String(item.dropFirst(2)), default: []].append(raw[index + 1])
                index += 2
            } else {
                positional.append(item)
                index += 1
            }
        }
    }

    func value(_ name: String) -> String? { flags[name]?.last }
    func values(_ name: String) -> [String] { flags[name] ?? [] }
}

func parseDay(_ text: String) throws -> Date {
    let formatter = DateFormatter()
    formatter.calendar = .current
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd"
    guard let date = formatter.date(from: text) else { throw CLIError(message: "bad date '\(text)', expected YYYY-MM-DD") }
    return date
}

func parseTime(_ text: String) throws -> TimeInterval {
    let parts = text.split(separator: ":").map { Double($0) }
    guard !parts.isEmpty, parts.count <= 3, !parts.contains(where: { $0 == nil }) else {
        throw CLIError(message: "bad time '\(text)', expected seconds, mm:ss or h:mm:ss")
    }
    return parts.reduce(0) { $0 * 60 + $1! }
}

func filter(from args: Arguments) throws -> LibraryFilter {
    var result = LibraryFilter(tag: args.value("tag"))
    if let from = args.value("from") { result.from = try parseDay(from) }
    if let to = args.value("to") {
        result.until = Calendar.current.date(byAdding: .day, value: 1, to: try parseDay(to))
    }
    if let source = args.value("source") {
        guard let kind = LibrarySourceKind(rawValue: source) else { throw CLIError(message: "source must be pendant, mac or imported") }
        result.source = kind
    }
    return result
}

func limit(from args: Arguments, default fallback: Int) throws -> Int {
    guard let text = args.value("limit") else { return fallback }
    guard let n = Int(text), n > 0 else { throw CLIError(message: "--limit must be a positive number") }
    return n
}

// MARK: output

let encoder: JSONEncoder = {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    return encoder
}()

func emit<T: Encodable>(_ value: T) throws {
    FileHandle.standardOutput.write(try encoder.encode(value) + Data("\n".utf8))
}

struct Summary: Encodable {
    let id: UUID
    let title: String
    let startedAt: Date
    let durationSeconds: Int?
    let source: String
    let state: String
    let tags: [String]
    let preview: String?

    init(_ recording: LibraryRecording, previewLimit: Int = 280) {
        id = recording.id
        title = recording.title
        startedAt = recording.startedAt
        durationSeconds = recording.duration.map { Int($0) }
        source = recording.deviceName
        state = recording.processingState.rawValue
        tags = recording.tags
        preview = previewLimit > 0 ? recording.semanticPreview.map { String($0.prefix(previewLimit)) } : nil
    }
}

struct Segment: Encodable {
    /// The time of day the line starts, 24-hour ("14:32:05"). `start` and `end` are offsets into the audio.
    let time: String
    let start: String
    let end: String
    let text: String
    let speaker: String?
    /// The language of the line ("hi").
    let language: String?

    /// The speaker is the name the user gave the label ("Anna"), or the label itself ("Speaker 1").
    init(_ segment: TranscriptSegment, in recording: LibraryRecording) {
        time = recording.clockText(atOffset: segment.startTime)
        start = clock(segment.startTime)
        end = clock(segment.endTime)
        text = segment.text
        speaker = segment.speaker.map(recording.speakerName)
        language = segment.language ?? recording.language
    }
}

func clock(_ seconds: TimeInterval) -> String {
    let total = Int(seconds)
    return total >= 3600
        ? String(format: "%d:%02d:%02d", total / 3600, total % 3600 / 60, total % 60)
        : String(format: "%d:%02d", total / 60, total % 60)
}

struct TaskView: Encodable {
    let id: UUID
    let text: String
    let state: String
    let owner: String?
    let recordingID: UUID
    let recordingTitle: String
    let recordingStartedAt: Date

    init(_ item: ActionItem, in recording: LibraryRecording) {
        id = item.id
        text = item.text
        state = item.state.rawValue
        owner = item.owner
        recordingID = recording.id
        recordingTitle = recording.title
        recordingStartedAt = recording.startedAt
    }
}

struct Artifact: Encodable { let kind: String; let text: String }

struct Detail: Encodable {
    let summary: Summary
    let notes: String
    /// The language with the most speech, and every language, that one first.
    let language: String?
    let languages: [String]
    let hasTranscript: Bool
    let transcriptSegments: Int
    let decisions: [String]
    let openQuestions: [String]
    /// Real names for diarized labels, e.g. "Speaker 1": "Anna". The transcript already uses them.
    let speakerNames: [String: String]
    /// Includes the latest "clean text" (the transcript written out as readable prose), if one was made.
    let artifacts: [Artifact]
    let tasks: [TaskView]

    init(_ recording: LibraryRecording) {
        summary = Summary(recording, previewLimit: 0)
        notes = recording.notes
        language = recording.language
        languages = recording.languages
        hasTranscript = !recording.transcriptSegments.isEmpty
        transcriptSegments = recording.visibleSegments.count
        decisions = recording.decisions
        openQuestions = recording.openQuestions
        speakerNames = recording.speakerNames
        artifacts = recording.generatedArtifacts.map { Artifact(kind: $0.kind, text: $0.text) }
        tasks = recording.actionItems.map { TaskView($0, in: recording) }
    }
}

struct Hit: Encodable {
    let recording: Summary
    let score: Int
    let matchedFields: [String]
    let segments: [Segment]
}

func fold(_ text: String) -> String { text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) }

func words(_ text: String) -> [String] {
    fold(text).split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
}

// MARK: commands

func resolve(_ text: String?, in recordings: [LibraryRecording]) throws -> LibraryRecording {
    guard let text else { throw CLIError(message: "missing recording id") }
    do {
        let id = try recordings.map(\.id).resolve(text)
        return recordings.first { $0.id == id }!
    } catch LibraryIDError.notFound(let text) {
        throw CLIError(message: "no recording matches '\(text)'")
    } catch LibraryIDError.ambiguous(let text, let ids) {
        throw CLIError(message: "'\(text)' is ambiguous: \(ids.map { String($0.uuidString.prefix(8)) }.joined(separator: ", "))")
    }
}

func findTask(_ text: String?, in recordings: [LibraryRecording]) throws -> (LibraryRecording, Int) {
    guard let text else { throw CLIError(message: "missing task id") }
    let all = recordings.flatMap { recording in recording.actionItems.map { ($0.id, recording.id) } }
    do {
        let id = try all.map(\.0).resolve(text)
        let owner = all.first { $0.0 == id }!.1
        let recording = recordings.first { $0.id == owner }!
        return (recording, recording.actionItems.firstIndex { $0.id == id }!)
    } catch LibraryIDError.notFound(let text) {
        throw CLIError(message: "no task matches '\(text)'")
    } catch LibraryIDError.ambiguous(let text, _) {
        throw CLIError(message: "task id '\(text)' is ambiguous, use more characters")
    }
}

func run(_ raw: [String]) async throws {
    var raw = raw
    var root = AppIdentity.libraryRoot()
    if let flag = raw.firstIndex(of: "--library") {
        guard flag + 1 < raw.count else { throw CLIError(message: "--library needs a value") }
        root = URL(fileURLWithPath: raw[flag + 1], isDirectory: true)
        raw.removeSubrange(flag...flag + 1)
    }
    let includesPrivate = raw.contains("--include-private")
    raw.removeAll { $0 == "--include-private" }
    guard let command = raw.first, command != "help", command != "--help" else { print(usage); return }
    let args = try Arguments(Array(raw.dropFirst()))

    // These two never open the store: opening it creates the library folder, and the export must change nothing.
    if command == "export" || command == "export-done" {
        if includesPrivate { throw CLIError(message: "\(command) never has private recordings") }
        if command == "export" { // checks the folder itself
            let json = try LibraryExport.read(root: root).json()
            signal(SIGPIPE, SIG_IGN) // a closed pipe must be an error here, not a silent stop
            try FileHandle.standardOutput.write(contentsOf: json)
        } else {
            try LibraryExport.requireLibraryFolder(root)
            guard let text = args.value("at") else { throw CLIError(message: "export-done needs --at <ISO time>") }
            guard let date = ExportReceipt.date(from: text) else {
                throw CLIError(message: "bad time '\(text)', expected ISO 8601 such as 2026-12-20T09:15:00Z")
            }
            try ExportReceipt(importedAt: date).write(in: root)
        }
        return
    }

    let store = try LocalLibraryStore(rootURL: root)
    let library = await store.recordings()
    let access = RecordingAccess(root: root)
    let hidden = includesPrivate ? [] : try access.hiddenIDs(in: library)
    let mayUse: @Sendable (LibraryRecording) -> Bool = { includesPrivate || !$0.isPrivate && !hidden.contains($0.id) }
    let recordings = library.filter(mayUse)

    /// Changes only what `change` touches, on the latest stored copy, under the store's lock.
    func update(_ id: UUID, _ change: (inout LibraryRecording) -> Void) async throws -> LibraryRecording {
        let updated = try await store.update(id: id) {
            // Looked at again: the owner may have marked it meanwhile.
            if mayUse($0) { change(&$0) }
        }
        return updated
    }

    switch command {
    case "search":
        guard let query = args.positional.first else { throw CLIError(message: "search needs a query") }
        let wanted = try filter(from: args)
        let queryWords = Set(words(query))
        let hits = await store.search(query).filter { mayUse($0.recording) && wanted.matches($0.recording) }.prefix(try limit(from: args, default: 20))
        try emit(hits.map { hit in
            let segments = hit.recording.visibleSegments.filter { !queryWords.isDisjoint(with: words($0.text)) }.prefix(3)
            return Hit(recording: Summary(hit.recording), score: hit.score,
                       matchedFields: hit.matchedFields.map(\.rawValue).sorted(), segments: segments.map { Segment($0, in: hit.recording) })
        })

    case "list":
        let wanted = try filter(from: args)
        let rows = recordings.filter(wanted.matches).sorted { $0.startedAt > $1.startedAt }.prefix(try limit(from: args, default: 50))
        try emit(rows.map { Summary($0) })

    case "show":
        try emit(Detail(try resolve(args.positional.first, in: recordings)))

    case "transcript":
        let recording = try resolve(args.positional.first, in: recordings)
        let start = try args.value("start").map(parseTime)
        let end = try args.value("end").map(parseTime)
        // Lines the user hid (background music, noise) are not part of what was said.
        var visible = recording
        visible.transcriptSegments = recording.visibleSegments
        try emit(visible.transcript(from: start, to: end).map { Segment($0, in: recording) })

    case "tasks":
        let state = args.value("state") ?? "open"
        guard ["open", "completed", "all"].contains(state) else { throw CLIError(message: "state must be open, completed or all") }
        let wanted = try filter(from: args)
        let rows = recordings.filter(wanted.matches).sorted { $0.startedAt > $1.startedAt }.flatMap { recording in
            recording.actionItems.filter { state == "all" || $0.state.rawValue == state }.map { TaskView($0, in: recording) }
        }
        try emit(rows)

    case "day":
        guard let text = args.positional.first else { throw CLIError(message: "day needs a date") }
        let start = try parseDay(text)
        let wanted = LibraryFilter(from: start, until: Calendar.current.date(byAdding: .day, value: 1, to: start))
        try emit(recordings.filter(wanted.matches).sorted { $0.startedAt < $1.startedAt }.map { Summary($0, previewLimit: 600) })

    case "edit":
        let id = try resolve(args.positional.first, in: recordings).id
        let updated = try await update(id) { recording in
            if let title = args.value("title") { recording.title = title }
            if let notes = args.value("notes") { recording.notes = notes }
            for extra in args.values("append-notes") { recording.notes += (recording.notes.isEmpty ? "" : "\n") + extra }
            for tag in args.values("add-tag") where !recording.tags.contains(where: { $0.caseInsensitiveCompare(tag) == .orderedSame }) {
                recording.tags.append(tag)
            }
            for tag in args.values("remove-tag") { recording.tags.removeAll { $0.caseInsensitiveCompare(tag) == .orderedSame } }
        }
        if !includesPrivate && updated.isPrivate {
            try emit(["id": updated.id.uuidString, "status": "private"])
        } else {
            if !includesPrivate { try access.require([updated]) }
            try emit(Detail(updated))
        }

    case "transcribe":
        guard !args.positional.isEmpty else { throw CLIError(message: "transcribe needs at least one <id>") }
        let ids = try args.positional.map { try resolve($0, in: recordings).id }
        // Looked at again under the lock: the app may have begun with one of them.
        try await store.update(ids: ids) { all in
            for at in all.indices where mayUse(all[at]) && all[at].processingState == .captured && all[at].transcriptSegments.isEmpty && all[at].mediaRelativePath != nil {
                all[at].skipTranscription = false
            }
        }
        let now = await store.recordings()
        print("\(now.count { ids.contains($0.id) && $0.processingState == .captured && !$0.skipTranscription }) of \(ids.count) wait for the app")

    case "task":
        let rest = Array(args.positional.dropFirst())
        switch args.positional.first {
        case "add":
            guard rest.count >= 2 else { throw CLIError(message: "task add <recording-id> <text>") }
            let id = try resolve(rest[0], in: recordings).id
            let text = rest.dropFirst().joined(separator: " ")
            let item = ActionItem(text: text, recordingID: id, editedFrom: text)
            let updated = try await update(id) { $0.actionItems.append(item) }
            try emit(TaskView(item, in: updated))
        case "done", "reopen", "delete", "edit":
            let verb = args.positional.first!
            let (owner, index) = try findTask(rest.first, in: recordings)
            let taskID = owner.actionItems[index].id
            if verb == "edit", rest.count < 2 { throw CLIError(message: "task edit <task-id> <text>") }
            var result: ActionItem?
            let updated = try await update(owner.id) { recording in
                // Re-find by id: the task may have moved or vanished since it was read.
                guard let at = recording.actionItems.firstIndex(where: { $0.id == taskID }) else { return }
                switch verb {
                case "done": recording.actionItems[at].state = .completed
                case "reopen": recording.actionItems[at].state = .open
                case "edit": recording.actionItems[at].edit(text: rest.dropFirst().joined(separator: " "))
                default: break
                }
                result = recording.actionItems[at]
                if verb == "delete" { recording.actionItems.remove(at: at) }
            }
            guard let item = result else { throw CLIError(message: "task no longer exists") }
            try emit(TaskView(item, in: updated))
        default:
            throw CLIError(message: "task add|done|reopen|delete|edit")
        }

    default:
        throw CLIError(message: "unknown command '\(command)'\n\n\(usage)")
    }
}

do {
    try await run(Array(CommandLine.arguments.dropFirst()))
} catch let error as CLIError {
    FileHandle.standardError.write(Data("error: \(error.message)\n".utf8))
    exit(1)
} catch {
    FileHandle.standardError.write(Data("error: \((error as? LocalizedError)?.errorDescription ?? "\(error)")\n".utf8))
    exit(1)
}
