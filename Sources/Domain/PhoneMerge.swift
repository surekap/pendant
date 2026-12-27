import Foundation

/// Puts a change from the iPhone into a recording, also when the same thing changed on the Mac since the iPhone saw it.
/// No text is ever lost: what does not show goes into the notes. Doing the same change again does no harm, so a stop
/// between saving the library and noting the change is safe.
public enum PhoneMerge {
    public static let notesMark = "--- From the iPhone ---"

    /// What a person changed on the Mac and when. Titles and names also change without a person; then the iPhone's wins.
    public enum Field: Hashable, Sendable {
        case title, speaker(String)
        public var key: String {
            switch self {
            case .title: "title"
            case .speaker(let label): "speaker " + label
            }
        }
    }

    /// `macEditedAt` is when a person last changed this very field on the Mac. A delete is not done here.
    /// `mayShare`: the iPhone saw this very version, so it can remove the Private mark. Otherwise the mark stays (`.merged`).
    public static func apply(_ change: PhoneChange, to recording: inout LibraryRecording, macEditedAt: Date?, mayShare: Bool = true) -> ChangeResult {
        let phoneIsNewer = macEditedAt.map { change.madeAt >= $0 } ?? true
        switch change.edit {
        case .title(let old, let new):
            let current = recording.title
            if current == new { return .applied }
            if current == old || recording.hasGeneratedTitle || blank(current) == nil { recording.title = new; return .applied }
            if phoneIsNewer { recording.title = new }
            addNote("Other title", phoneIsNewer ? current : new, to: &recording)
            return .merged

        case .notes(let old, let new):
            let current = recording.notes
            if current == new { return .applied }
            if current == old || blank(current) == nil { recording.notes = new; return .applied }
            // An earlier change of the iPhone put lines at the end, such as another title. They are no edit on the Mac.
            if let lines = ownLines(after: new, in: current), !lines.isEmpty { return .applied }
            if let lines = ownLines(after: old, in: current) { recording.notes = new + (new.isEmpty ? "" : "\n") + lines; return .applied }
            if blank(new) == nil { return .merged } // emptied on the iPhone, but written in on the Mac
            let added = "\(notesMark)\n\(new)"
            if block(new, in: current) != nil { return .merged }
            // The next version of text that already stands below the Mac's.
            if blank(old) != nil, let place = block(old, in: current) {
                recording.notes.replaceSubrange(place, with: added)
            } else { recording.notes = "\(current)\n\n\(added)" }
            return .merged

        case .tags(let added, let removed):
            let shares = recording.isPrivate && removed.contains(where: PrivateMark.isMark) && !added.contains(where: PrivateMark.isMark)
            recording.tags.removeAll { PrivateMark.isMark($0) ? shares && mayShare : removed.contains($0) && !added.contains($0) }
            addTags(added, to: &recording)
            return shares && !mayShare ? .merged : .applied

        case .task(let old, let new):
            return applyTask(old: old, new: new, changeID: change.id, to: &recording)

        case .speakerName(let label, let old, let new):
            let current = blank(recording.speakerNames[label]), old = blank(old), new = blank(new)
            let isGuess = recording.guessedSpeakerLabels.contains(label)
            let isOtherVoice = recording.speakersChangedAt.map { changed in change.seenUpdatedAt.map { $0 < changed } ?? true } ?? false
            if isOtherVoice || !recording.transcriptSegments.contains(where: { $0.speaker == label }) {
                guard let new else { return .merged }
                addNote("Name for \(label) in an earlier transcript", new, to: &recording)
                return .merged
            }
            if current != new, current != old, current != nil, !isGuess {
                if phoneIsNewer { setName(new, of: label, in: &recording) }
                if let other = phoneIsNewer ? current : new { addNote("Other name for \(label)", other, to: &recording) }
                return .merged
            }
            setName(new, of: label, in: &recording)
            return .applied

        case .delete:
            return .failed
        }
    }

    /// The recording of the change was merged into this one. Its labels, title and old values say nothing about this one, so
    /// only what the person wrote goes in, and nothing is removed.
    public static func applyToHolder(_ change: PhoneChange, _ recording: inout LibraryRecording) -> ChangeResult {
        switch change.edit {
        case .title(_, let new):
            if recording.hasGeneratedTitle, blank(new) != nil { recording.title = new } else if recording.title != new { addNote("Other title", new, to: &recording) }
        case .notes(_, let new):
            guard blank(new) != nil, recording.notes != new else { break }
            let added = "\(notesMark)\n\(new)"
            if blank(recording.notes) == nil { recording.notes = new } else if block(new, in: recording.notes) == nil { recording.notes += "\n\n\(added)" }
        case .tags(let added, _):
            addTags(added, to: &recording)
        case .task(let old, let new):
            guard let new else { break }
            _ = applyTask(old: nil, new: ActionItem(id: old == nil ? new.id : change.id, text: new.text, owner: new.owner, state: new.state,
                                                    editedFrom: new.editedFrom ?? new.text, sentToReminders: new.sentToReminders),
                          changeID: change.id, to: &recording)
        case .speakerName(let label, _, let new):
            if let new = blank(new) { addNote("Name for \(label) in a part that was a recording of its own", new, to: &recording) }
        case .delete:
            return .failed
        }
        return .merged
    }

    private static func addTags(_ added: [String], to recording: inout LibraryRecording) {
        for tag in added where !recording.tags.contains(tag) && !(PrivateMark.isMark(tag) && recording.isPrivate) { recording.tags.append(tag) }
    }

    private static func applyTask(old: ActionItem?, new: ActionItem?, changeID: UUID, to recording: inout LibraryRecording) -> ChangeResult {
        func same(_ a: ActionItem, _ b: ActionItem) -> Bool { a.text == b.text && a.owner == b.owner && a.state == b.state }
        /// The Mac's list finds the recording of an item by `recordingID`, and a new summary keeps only items that are the
        /// user's own (`editedFrom`).
        func item(_ new: ActionItem, id: UUID) -> ActionItem {
            ActionItem(id: id, text: new.text, owner: new.owner, state: new.state, recordingID: recording.id,
                       sourceSegmentID: new.sourceSegmentID, editedFrom: new.editedFrom ?? new.text, sentToReminders: new.sentToReminders)
        }
        guard let old else {
            guard let new else { return .applied }
            if !recording.actionItems.contains(where: { $0.id == new.id }) { recording.actionItems.append(item(new, id: new.id)) }
            return .applied
        }
        // A new summary gives the same task another ID.
        let place = recording.actionItems.firstIndex { $0.id == old.id } ?? recording.actionItems.firstIndex { same($0, old) }
        guard let new else {
            guard let place else { return .applied }
            guard same(recording.actionItems[place], old) else { return .merged } // changed on the Mac: it stays
            recording.actionItems.remove(at: place)
            return .applied
        }
        if place.map({ same(recording.actionItems[$0], new) }) ?? recording.actionItems.contains(where: { same($0, new) }) { return .applied }
        if let place, same(recording.actionItems[place], old) {
            if old.text != new.text { recording.actionItems[place].edit(text: new.text) }
            recording.actionItems[place].owner = new.owner
            recording.actionItems[place].state = new.state
            // Also after only a tick, so that the next summary keeps the change.
            recording.actionItems[place].editedFrom = recording.actionItems[place].editedFrom ?? old.text
            return .applied
        }
        // Changed or removed on the Mac: the version of the iPhone stands beside it, under the ID of the change.
        if !recording.actionItems.contains(where: { $0.id == changeID }) {
            recording.actionItems.insert(item(new, id: changeID), at: place.map { $0 + 1 } ?? recording.actionItems.endIndex)
        }
        return .merged
    }

    private static func setName(_ name: String?, of label: String, in recording: inout LibraryRecording) {
        recording.speakerNames[label] = name
        recording.guessedSpeakerLabels.remove(label) // a typed name is no guess
    }

    /// The last block of the iPhone with exactly this text. A block that only begins with it is another one.
    private static func block(_ text: String, in notes: String) -> Range<String.Index>? {
        var end = notes.endIndex
        while let place = notes.range(of: "\(notesMark)\n\(text)", options: .backwards, range: notes.startIndex..<end) {
            let rest = notes[place.upperBound...]
            if rest.hasPrefix("\n\n\(notesMark)\n") || ownLines(after: text, in: text + rest) != nil { return place }
            end = place.upperBound > place.lowerBound ? notes.index(before: place.upperBound) : place.lowerBound
        }
        return nil
    }

    /// What comes after `text` when that is only lines of `addNote`, or nothing. Nil otherwise.
    private static func ownLines(after text: String, in notes: String) -> String? {
        guard notes.hasPrefix(text) else { return nil }
        var rest = String(notes.dropFirst(text.count))
        if !text.isEmpty, !rest.isEmpty { guard rest.hasPrefix("\n") else { return nil }; rest.removeFirst() }
        let isOwn = rest.components(separatedBy: "\n").allSatisfy { $0.hasPrefix("Other title: ") || $0.hasPrefix("Other name for ") || $0.hasPrefix("Name for Speaker ") }
        return rest.isEmpty || isOwn ? rest : nil
    }

    private static func addNote(_ what: String, _ text: String, to recording: inout LibraryRecording) {
        guard blank(text) != nil else { return }
        let line = "\(what): \(text)"
        guard !recording.notes.components(separatedBy: "\n").contains(line) else { return }
        recording.notes += (recording.notes.isEmpty ? "" : "\n") + line
    }

    private static func blank(_ text: String?) -> String? {
        let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }
}
