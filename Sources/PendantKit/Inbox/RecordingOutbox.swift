import Domain
import Foundation

/// What the iPhone still must send to the inbox of the Mac, for one store of sound parts. The transport is not in here: it
/// takes the next bundle, sends it to `/v1/recordings`, and gives the answer back.
///
/// It never deletes sound. Its own notes (one file for each recording) can be lost: then everything goes again, and the Mac
/// answers with the same hashes.
public actor RecordingOutbox {
    public struct Bundle: Sendable {
        public var data: Data
        /// For the header `X-SHA256`.
        public var sha256: String
        public var names: [String]
    }

    public struct Progress: Equatable, Sendable {
        public var waiting: Int
        /// The Mac has something else with this name, or the item is damaged. Sending it again does not help.
        public var refused: Int
        /// The last place that the Mac told (`RecordingState.Place`).
        public var place: String?
        public init(waiting: Int, refused: Int, place: String? = nil) { (self.waiting, self.refused, self.place) = (waiting, refused, place) }
    }

    private struct Note: Codable {
        var confirmed: Set<String> = []
        var refused: Set<String> = []
        var place: String?
        var isStopped: Bool { place == RecordingState.Place.deleted || place == RecordingState.Place.textOnly }
    }
    private struct Item { var name: InboxName; var file: URL }

    private let parts: SoundPartStore
    private let originals: URL?
    private let notesFolder: URL
    private var notes: [UUID: Note] = [:]

    /// `originals` has one folder for each recording, and in it files with their SHA-256 as the name. `notes` is a folder only
    /// for this outbox.
    public init(parts: SoundPartStore, originals: URL? = nil, notes: URL) { (self.parts, self.originals, self.notesFolder) = (parts, originals, notes) }

    /// The next items that the Mac has not confirmed: first the sound, because it gives the text, then the original. Nil when
    /// nothing waits. `excluding`: names that are on their way. `skipping`: recordings that must not go now, such as one that runs.
    public func next(excluding: Set<String> = [], skipping: Set<UUID> = []) throws -> Bundle? {
        var chosen: [BundledPage] = [], sizes: [Int] = []
        search: for id in recordings() where !skipping.contains(id) {
            let note = note(id)
            if note.isStopped { continue }
            // A file that cannot be read now waits. The others go.
            for item in (try? items(of: id)) ?? [] {
                let name = item.name.text
                guard !note.confirmed.contains(name), !note.refused.contains(name), !excluding.contains(name) else { continue }
                guard let data = try? data(of: item) else { continue }
                sizes.append(data.count)
                guard PageBundle.count(thatFits: sizes) == sizes.count else { break search }
                chosen.append(BundledPage(name: name, sha256: PendantPageLedger.sha256Hex(data), data: data))
            }
        }
        guard !chosen.isEmpty else { return nil }
        let data = try PageBundle.encode(chosen)
        return Bundle(data: data, sha256: PendantPageLedger.sha256Hex(data), names: chosen.map(\.name))
    }

    /// The answer to a bundle. An item counts as confirmed only when the Mac gave the hash of the bytes that are here now.
    /// Gives back how many items need not go again. With 0, wait before the next try: the same bundle would go round and round.
    @discardableResult
    public func apply(_ answer: PagesAnswer) throws -> Int {
        var changed: Set<UUID> = [], settled = 0
        for item in answer.pages {
            guard let name = InboxName(item.name) else { continue }
            let id = name.recording
            var note = note(id)
            switch item.problem {
            case nil:
                guard let hash = item.sha256, let file = file(name), let data = try? data(of: Item(name: name, file: file)), PendantPageLedger.sha256Hex(data) == hash.lowercased() else { continue }
                note.confirmed.insert(item.name)
            case PageAnswer.Problem.alreadyHere?: note.confirmed.insert(item.name)
            case PageAnswer.Problem.deleted?: note.place = RecordingState.Place.deleted
            case PageAnswer.Problem.textOnly?: note.place = RecordingState.Place.textOnly
            case PageAnswer.Problem.conflict?, PageAnswer.Problem.damaged?, PageAnswer.Problem.badName?: note.refused.insert(item.name)
            default: continue // it goes again
            }
            notes[id] = note
            changed.insert(id)
            settled += 1
        }
        for id in changed { try save(id) }
        return settled
    }

    /// All states of the Mac, from `GET /v1/recordings`. What the Mac does not have any more goes again.
    public func apply(_ states: [RecordingState]) throws {
        let states = Dictionary(states.map { ($0.id, $0) }) { first, _ in first }
        for id in recordings() {
            let old = note(id), state = states[id]
            var note = old
            note.place = state?.place
            if state?.place == RecordingState.Place.problem { continue } // the Mac cannot say what it has
            // Another Mac, or an empty inbox: that one can take what the old one refused.
            if state == nil, !old.confirmed.isEmpty { note.refused = [] }
            if !note.isStopped {
                let end = parts.files(of: id).last.flatMap { parts.part(in: $0, of: id) }.flatMap { $0.header.end == nil ? nil : InboxName.part(recording: id, number: $0.header.number).text }
                let missing = Set(state?.missing ?? [])
                // Without the end that the Mac confirmed, nobody knows how many parts are gone.
                let lostParts = state == nil || (state?.hasEnd == false && end.map(note.confirmed.contains) == true)
                note.confirmed = note.confirmed.filter { text in
                    switch InboxName(text) {
                    case .part(_, let number)?: return !lostParts && !missing.contains(number)
                    case .piece(_, let hash, let index, _)?:
                        guard let original = state?.originals.first(where: { $0.sha256 == hash }) else { return false }
                        return !original.missing.contains(index)
                    case nil: return false
                    }
                }
            }
            guard note.confirmed != old.confirmed || note.refused != old.refused || note.place != old.place else { continue }
            notes[id] = note
            try save(id)
        }
    }

    /// The recording was deleted on this iPhone, and the Mac knows it. Only the note goes.
    public func forget(_ id: UUID) {
        notes[id] = nil
        try? FileManager.default.removeItem(at: noteFile(id))
    }

    /// The Mac confirmed something of it, also when a person deleted the recording there later.
    public func wentOut(_ id: UUID) -> Bool { !note(id).confirmed.isEmpty }

    public func progress(of id: UUID) throws -> Progress {
        let note = note(id), names = try items(of: id).map(\.name.text)
        return Progress(waiting: note.isStopped ? 0 : names.count { !note.confirmed.contains($0) && !note.refused.contains($0) },
                        refused: names.count { note.refused.contains($0) && !note.confirmed.contains($0) }, place: note.place)
    }

    /// For copies that the iPhone need not keep: the Mac confirmed every part and all of the original, and shows the recording
    /// in its library. `state` must be new.
    public func mayDeleteCopy(of id: UUID, state: RecordingState) throws -> Bool {
        let items = try items(of: id), confirmed = note(id).confirmed
        guard state.id == id, state.place == RecordingState.Place.library, state.isComplete, !items.isEmpty, items.allSatisfy({ confirmed.contains($0.name.text) }) else { return false }
        return try originalFiles(of: id).allSatisfy { file in state.originals.contains { $0.sha256 == file.lastPathComponent && $0.isWhole } }
    }

    // MARK: - Files

    private func recordings() -> [UUID] {
        var ids = Set(names(in: parts.folder).compactMap(UUID.init(uuidString:)))
        if let originals { ids.formUnion(names(in: originals).compactMap(UUID.init(uuidString:))) }
        return ids.sorted { $0.uuidString < $1.uuidString }
    }

    private func names(in folder: URL) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted() }

    private func originalFiles(of id: UUID) throws -> [URL] {
        guard let home = originals?.appendingPathComponent(id.uuidString, isDirectory: true) else { return [] }
        return names(in: home).filter(InboxName.isHash).map(home.appendingPathComponent)
    }

    private func items(of id: UUID) throws -> [Item] {
        let sound = parts.files(of: id).compactMap { file in
            Int(file.deletingPathExtension().lastPathComponent).map { Item(name: .part(recording: id, number: $0), file: file) }
        }
        return try sound + originalFiles(of: id).flatMap { file in
            let bytes = try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int ?? 0, count = (bytes + InboxName.pieceBytes - 1) / InboxName.pieceBytes
            return (0..<count).map { Item(name: .piece(recording: id, original: file.lastPathComponent, index: $0, count: count), file: file) }
        }
    }

    private func file(_ name: InboxName) -> URL? {
        switch name {
        case .part(let id, let number): parts.folder.appendingPathComponent(id.uuidString).appendingPathComponent(String(format: "%08d.part", number))
        case .piece(let id, let original, _, _): originals?.appendingPathComponent(id.uuidString).appendingPathComponent(original)
        }
    }

    private func data(of item: Item) throws -> Data {
        guard case .piece(_, _, let index, _) = item.name else { return try Data(contentsOf: item.file) }
        let handle = try FileHandle(forReadingFrom: item.file)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(index * InboxName.pieceBytes))
        return try handle.read(upToCount: InboxName.pieceBytes) ?? Data()
    }

    private func noteFile(_ id: UUID) -> URL { notesFolder.appendingPathComponent("\(id.uuidString).json") }

    private func note(_ id: UUID) -> Note {
        if let note = notes[id] { return note }
        let note = (try? Data(contentsOf: noteFile(id))).flatMap { try? JSONDecoder().decode(Note.self, from: $0) } ?? Note()
        notes[id] = note
        return note
    }

    private func save(_ id: UUID) throws {
        try FileManager.default.createDirectory(at: notesFolder, withIntermediateDirectories: true)
        try JSONEncoder().encode(note(id)).write(to: noteFile(id), options: .atomic)
    }
}
