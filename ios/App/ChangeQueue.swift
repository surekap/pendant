import Domain
import Foundation

/// The edits that the Mac does not have yet. Each is on the disk before the screen shows it as made, and leaves the list
/// only after the Mac has answered and its new library is here, or when the person says so.
struct ChangeQueue {
    struct Item: Codable, Equatable, Identifiable {
        enum State: String, Codable {
            case waiting
            /// Done on the Mac. The saved copy of the library is older, so the edit is still shown over it.
            case done
            case needsDecision, notFound
            /// The Mac cannot take this change at all.
            case refused
        }

        var change: PhoneChange
        var state = State.waiting
        /// What the Mac said.
        var message: String?
        /// The title of the recording, for messages about one that is gone.
        var title: String
        var id: UUID { change.id }
        /// The screen shows the library with this edit.
        var isShown: Bool { state == .waiting || state == .done }
        var needsThePerson: Bool { state == .needsDecision || state == .notFound || state == .refused || isHeldUp }
        /// The Mac could not make it until now. It is tried again, and the person can drop it.
        var isHeldUp: Bool { state == .waiting && message != nil }
    }

    /// Something that the person should know, until they close it.
    struct Message: Codable, Equatable, Identifiable {
        var id = UUID()
        var title: String
        var text: String
    }

    private struct Saved: Codable {
        var items: [Item] = []
        var messages: [Message] = []
    }

    private let file: URL
    private var saved = Saved()
    var items: [Item] { saved.items }
    var messages: [Message] { saved.messages }

    /// A file that cannot be read is an error, never an empty list.
    init(file: URL) throws {
        self.file = file
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        saved = try PhoneLink.decoder.decode(Saved.self, from: Data(contentsOf: file))
    }

    private mutating func save(_ new: Saved) throws {
        try PhoneLink.encoder.encode(new).write(to: file, options: .atomic)
        // Through to the storage: an edit must also survive an empty battery.
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        try handle.synchronize()
        saved = new
    }

    private mutating func update(_ change: (inout Saved) -> Void) throws {
        var new = saved
        change(&new)
        try save(new)
    }

    mutating func add(_ change: PhoneChange, title: String) throws { try update { $0.items.append(Item(change: change, title: title)) } }

    /// At most one change of each recording, the oldest one, in the order in which they were made. A held up one is sent
    /// alone, after the others.
    func next() -> [PhoneChange] {
        var seen: Set<UUID> = []
        return Array(items.filter { $0.state == .waiting && seen.insert($0.change.recordingID).inserted }.map(\.change).prefix(PhoneLink.maximumChanges))
    }

    /// Takes the answers of the Mac. A change without an answer stays as it is.
    mutating func take(_ answers: [ChangeAnswer]) throws {
        try update { saved in
            for answer in answers {
                guard let place = saved.items.firstIndex(where: { $0.id == answer.id && $0.state == .waiting }) else { continue }
                saved.items[place].message = answer.message
                switch answer.result {
                case .applied, .alreadyApplied: saved.items[place].state = .done
                case .merged:
                    saved.items[place].state = .done
                    saved.messages.append(Message(title: saved.items[place].title, text: answer.message
                        ?? "This recording was also changed on the Mac. Both versions were kept: look at its notes."))
                case .needsDecision: saved.items[place].state = .needsDecision
                case .notFound:
                    // To delete what is gone already is done.
                    if case .delete = saved.items[place].change.edit { saved.items[place].state = .done } else { saved.items[place].state = .notFound }
                case .failed: saved.items[place].message = answer.message ?? Self.heldUp
                }
            }
        }
    }

    private static let heldUp = "The Mac could not make this change until now. The app tries it again."

    /// The Mac gave an error for this change alone. `lasting`: it can never take it.
    mutating func failed(_ id: UUID, lasting: Bool) throws {
        guard let place = items.firstIndex(where: { $0.id == id && $0.state == .waiting }), lasting || items[place].message == nil else { return }
        try update {
            $0.items[place].state = lasting ? .refused : .waiting
            $0.items[place].message = lasting ? "The Mac cannot take this change." : Self.heldUp
        }
    }

    /// The library came from the Mac after these changes were answered.
    mutating func libraryCame(after done: Set<UUID>) throws {
        guard items.contains(where: { $0.state == .done && done.contains($0.id) }) else { return }
        try update { $0.items.removeAll { $0.state == .done && done.contains($0.id) } }
    }

    var doneIDs: Set<UUID> { Set(items.filter { $0.state == .done }.map(\.id)) }

    mutating func remove(_ id: UUID) throws { try update { $0.items.removeAll { $0.id == id } } }
    mutating func close(_ message: UUID) throws { try update { $0.messages.removeAll { $0.id == message } } }

    /// Replaces a change by a new one, for example a delete that the person confirmed again.
    mutating func replace(_ id: UUID, with change: PhoneChange, title: String) throws {
        try update {
            $0.items.removeAll { $0.id == id }
            $0.items.append(Item(change: change, title: title))
        }
    }

    /// The recording with the edits that are on their way. Nil when it was deleted here.
    func shown(_ recording: LibraryRecording) -> LibraryRecording? {
        var recording = recording
        for item in items where item.isShown && item.change.recordingID == recording.id {
            guard item.change.edit.apply(to: &recording) else { return nil }
        }
        return recording
    }
}

extension PhoneEdit {
    /// False when the recording is gone.
    func apply(to recording: inout LibraryRecording) -> Bool {
        switch self {
        case .title(_, let new): recording.title = new
        case .notes(_, let new): recording.notes = new
        case .tags(let added, let removed):
            recording.tags.removeAll(where: removed.contains)
            recording.tags += added.filter { !recording.tags.contains($0) }
        case .task(let old, let new):
            if let place = recording.actionItems.firstIndex(where: { $0.id == (old ?? new)?.id }) {
                if let new { recording.actionItems[place] = new } else { recording.actionItems.remove(at: place) }
            } else if let new {
                recording.actionItems.append(new)
            }
        case .speakerName(let label, _, let new):
            let name = new?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            recording.speakerNames[label] = name.isEmpty ? nil : name
            recording.guessedSpeakerLabels.remove(label)
        case .delete: return false
        }
        return true
    }

    /// In plain words, so that the person can see and copy what did not arrive.
    var text: String {
        switch self {
        case .title(_, let new): "New title: \(new)"
        case .notes(_, let new): "New notes: \(new)"
        case .tags(let added, let removed): "Tags: " + (added.map { "+\($0)" } + removed.map { "−\($0)" }).joined(separator: " ")
        case .task(_, let new?): "Task: \(new.text)\(new.state == .completed ? " (done)" : "")"
        case .task(let old, nil): "Removed task: \(old?.text ?? "")"
        case .speakerName(let label, _, let new): "\(label): \(new ?? "no name")"
        case .delete: "Delete the recording"
        }
    }
}
