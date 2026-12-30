import Crypto
import Domain
import Foundation

/// Sound parts and originals of all devices, on the Mac. The iPhone and the import of files both put them here. It is separate
/// from the page vault of the Pendant, and nothing here can free a page.
///
/// In the library folder: `Inbox/parts/<recording>/<number>.part`, `Inbox/originals/<recording>/<SHA-256>/<piece>-<pieces>`,
/// `Inbox/other-parts/<recording>/…` for a second, different copy and for damaged ones, and `Inbox/notes/<recording>.json`
/// for what became of a recording. An original is stored and never read. This can be the only copy of a recording: nothing
/// is removed here without the mark of a person in the note.
public actor RecordingInbox {
    public static let folderName = "Inbox"
    /// The sound for playback and transcription, made from the parts. It can be made again.
    public static let audioFolderName = "InboxAudio"
    /// Of the missing numbers in an answer.
    private static let mostMissing = 1_000

    /// The sound of a recording in the library: the parts in it, and its file.
    public struct Sound: Codable, Equatable, Sendable {
        /// Without the end part and damaged ones.
        public var numbers: [Int]
        /// In the library folder.
        public var path: String
    }

    /// What became of a recording.
    struct Note: Codable, Equatable {
        var version = 1
        var deletedAt: Date?
        var textOnlyAt: Date?
        /// Written before the row. After a crash it says which row is from here.
        var planned: Sound?
        /// What the row has.
        var done: Sound?
        /// The files that were there when the import last decided about this recording. With the same files it need not look again.
        var looked: [Int]?
        /// Sound came after the import, and a person had changed the row.
        var moreSound: Bool?
        // An older app removes the device from a row when it saves the library, and can delete the row.
        var device: String?
        var title: String?
        var wasPrivate: Bool?
        /// Text without sound: false before its row is saved, true after. It has no `Sound`, because nobody may use an empty path.
        var textRow: Bool?
        /// The hashes of the originals that are complete and right.
        var whole: [String]?

        var isMarked: Bool { deletedAt != nil || textOnlyAt != nil }
    }

    private struct GoodPart { var file: UInt64, bytes: UInt64, changed: Date, header: SoundPart.Header, isReadable: Bool }

    public enum Problem: Error, Equatable { case isDeleted, notHere, notReadable, notStored }

    public struct Result: Equatable, Sendable {
        public var answer = PagesAnswer(pages: [])
        /// The recordings that have something new.
        public var changed: Set<UUID> = []
    }

    nonisolated let libraryFolder: URL
    private let disk: DiskFlush
    private var notes: [UUID: Note] = [:]
    /// The parts that were read and are good. A changed file is read again, and each part one time after a start of the app.
    private var good: [UUID: [Int: GoodPart]] = [:]
    /// Originals with all pieces whose hash is wrong, so that nobody reads them again and again. New pieces remove them.
    private var notWhole: Set<String> = []
    private var lookedForLeftovers = false
    private var root: URL { libraryFolder.appendingPathComponent(Self.folderName, isDirectory: true) }
    private var fm: FileManager { .default }

    public init(libraryFolder: URL) { self.init(libraryFolder: libraryFolder, disk: .disk) }
    init(libraryFolder: URL, disk: DiskFlush) { (self.libraryFolder, self.disk) = (libraryFolder, disk) }

    private func folder(_ kind: String, _ id: UUID) -> URL { root.appendingPathComponent(kind, isDirectory: true).appendingPathComponent(id.uuidString, isDirectory: true) }
    private func partFile(_ id: UUID, _ number: Int) -> URL { folder("parts", id).appendingPathComponent(String(format: "%08d.part", number)) }
    private func noteFile(_ id: UUID) -> URL { root.appendingPathComponent("notes", isDirectory: true).appendingPathComponent("\(id.uuidString).json") }

    // MARK: - Storing

    /// Throws for a bundle that is not whole, and then stores nothing.
    public func store(_ bundle: Data) throws -> Result { try store(PageBundle.decode(bundle)) }

    /// An item gets its hash in the answer only after it is on the disk itself and was read back from there.
    public func store(_ items: [BundledPage]) -> Result {
        var result = Result(), written: [(place: Int, file: URL, hash: String, name: InboxName, isNew: Bool)] = [], folders: Set<URL> = []
        func answer(_ item: BundledPage, _ problem: String) { result.answer.pages.append(PageAnswer(name: item.name, problem: problem)) }
        for item in items {
            guard let name = InboxName(item.name) else { answer(item, PageAnswer.Problem.badName); continue }
            guard item.sha256Matches else { answer(item, PageAnswer.Problem.badHash); continue }
            // Without its note nobody can say if a person deleted it.
            guard let note = try? note(name.recording) else { answer(item, PageAnswer.Problem.notStored); continue }
            if note.deletedAt != nil { answer(item, PageAnswer.Problem.deleted); continue }
            if note.textOnlyAt != nil { answer(item, PageAnswer.Problem.textOnly); continue }
            do {
                let found = try place(item, as: name, folders: &folders)
                answer(item, found.problem ?? PageAnswer.Problem.notStored) // until the disk has it
                if found.problem == nil { written.append((result.answer.pages.count - 1, found.file, item.sha256.lowercased(), name, found.isNew)) }
            } catch { answer(item, PageAnswer.Problem.notStored) }
        }
        guard !folders.isEmpty || !written.isEmpty else { return result }
        do {
            for folder in folders { try disk.handOver(folder) }
            try disk.writeOut(root)
        } catch { return failed(result) }
        for item in written {
            guard let bytes = try? Data(contentsOf: item.file), PendantPageLedger.sha256Hex(bytes) == item.hash else { continue }
            result.answer.pages[item.place] = PageAnswer(name: result.answer.pages[item.place].name, sha256: item.hash)
            if item.isNew { result.changed.insert(item.name.recording) }
        }
        for case .piece(let id, let original, _, _) in Set(written.map(\.name)) {
            notWhole.remove(Self.key(id, original))
            checkWhole(id, original)
        }
        return result
    }

    /// What was kept apart, or was here before, is not surely on the disk either, so the sender must come again.
    private func failed(_ result: Result) -> Result {
        var result = result
        for place in result.answer.pages.indices where [PageAnswer.Problem.conflict, PageAnswer.Problem.damaged, PageAnswer.Problem.alreadyHere].contains(result.answer.pages[place].problem) {
            result.answer.pages[place].problem = PageAnswer.Problem.notStored
        }
        return result
    }

    private func place(_ item: BundledPage, as name: InboxName, folders: inout Set<URL>) throws -> (file: URL, problem: String?, isNew: Bool) {
        let file: URL
        var part: SoundPart?
        switch name {
        case .part(let id, let number):
            file = partFile(id, number)
            part = try? SoundPart(decoding: item.data)
            guard let part else { try keepApart(item, name, &folders); return (file, PageAnswer.Problem.damaged, false) }
            guard part.header.recording == id, part.header.number == number else { return (file, PageAnswer.Problem.badName, false) }
        case .piece(let id, let original, let index, let count):
            guard !item.data.isEmpty else { return (libraryFolder, PageAnswer.Problem.badName, false) }
            file = folder("originals", id).appendingPathComponent(original, isDirectory: true).appendingPathComponent(String(format: "%08d-%08d", index, count))
        }
        if fm.fileExists(atPath: file.path) {
            let old = try Data(contentsOf: file)
            if old == item.data {
                try disk.handOver(file) // an earlier flush may have failed
                add(file.deletingLastPathComponent(), to: &folders)
                return (file, nil, false)
            }
            guard let part else { try keepApart(item, name, &folders); return (file, PageAnswer.Problem.conflict, false) }
            if let before = try? SoundPart(decoding: old) {
                // Another version of an app can cut the same file in another way. Then the number means other sound.
                if let original = part.header.original, original.sha256 == before.header.original?.sha256,
                   part.header.samples == before.header.samples, part.header.end == before.header.end {
                    try disk.handOver(file)
                    add(file.deletingLastPathComponent(), to: &folders)
                    return (file, PageAnswer.Problem.alreadyHere, false)
                }
                try keepApart(item, name, &folders)
                return (file, PageAnswer.Problem.conflict, false)
            }
            // The one here went bad. It stays, apart.
            try keepApart(BundledPage(name: item.name, sha256: "", data: old), name, &folders)
            var note = try note(name.recording)
            if note.looked != nil {
                note.looked = nil
                try save(note, for: name.recording)
            }
        }
        try write(item.data, to: file, &folders)
        return (file, nil, true)
    }

    private func keepApart(_ item: BundledPage, _ name: InboxName, _ folders: inout Set<URL>) throws {
        let hash = PendantPageLedger.sha256Hex(item.data).prefix(16)
        let file = switch name {
        case .part(_, let number): String(format: "%08d-", number) + hash + ".part"
        case .piece(_, let original, let index, let count): "\(original)-\(index)-\(count)-" + hash
        }
        let url = folder("other-parts", name.recording).appendingPathComponent(file)
        if (try? Data(contentsOf: url)) == item.data {
            add(url.deletingLastPathComponent(), to: &folders)
            return try disk.handOver(url)
        }
        try write(item.data, to: url, &folders)
    }

    /// A complete file or none.
    private func write(_ data: Data, to file: URL, _ folders: inout Set<URL>) throws {
        let home = file.deletingLastPathComponent()
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        let new = home.appendingPathComponent(".\(file.lastPathComponent).new")
        do {
            try data.write(to: new)
            try disk.handOver(new)
            guard rename(new.path, file.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        } catch {
            try? fm.removeItem(at: new)
            throw error
        }
        add(home, to: &folders)
    }

    /// Each folder up to the library folder can be new, or an earlier flush of it failed.
    private func add(_ home: URL, to folders: inout Set<URL>) {
        var home = home
        while home.path.count >= libraryFolder.path.count { folders.insert(home); home.deleteLastPathComponent() }
    }

    // MARK: - Originals

    private struct Pieces { var files: [Int: URL] = [:], count = 0 }

    /// Nil when pieces with different counts are there: then nobody can say what belongs together.
    private func pieces(_ id: UUID, _ original: String) throws -> Pieces? {
        let home = folder("originals", id).appendingPathComponent(original, isDirectory: true)
        var all = Pieces()
        for name in try names(in: home) {
            let numbers = name.split(separator: "-").compactMap { Int($0) }
            guard numbers.count == 2 else { continue }
            guard all.count == 0 || all.count == numbers[1] else { return nil }
            all.count = numbers[1]
            all.files[numbers[0]] = home.appendingPathComponent(name)
        }
        return all
    }

    private static func key(_ id: UUID, _ original: String) -> String { "\(id.uuidString)/\(original)" }

    /// When all pieces are here: is the whole what its name says?
    private func checkWhole(_ id: UUID, _ original: String) {
        guard !notWhole.contains(Self.key(id, original)), var note = try? note(id), !(note.whole ?? []).contains(original), let all = try? pieces(id, original), all.count > 0, all.files.count == all.count else { return }
        var hash = SHA256()
        for index in 0..<all.count {
            guard let file = all.files[index], let data = try? Data(contentsOf: file) else { return }
            hash.update(data: data)
        }
        guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == original else { notWhole.insert(Self.key(id, original)); return }
        note.whole = (note.whole ?? []) + [original]
        try? save(note, for: id) // `states` tries again
    }

    /// The hashes of the originals of a recording that are here completely.
    public func wholeOriginals(of id: UUID) throws -> [String] { try note(id).whole ?? [] }

    /// Writes an original as one file.
    public func copyOriginal(_ original: String, of id: UUID, to file: URL) throws {
        guard try wholeOriginals(of: id).contains(original), let all = try pieces(id, original) else { throw Problem.notHere }
        guard fm.createFile(atPath: file.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        for index in 0..<all.count {
            guard let piece = all.files[index] else { throw Problem.notHere }
            try handle.write(contentsOf: Data(contentsOf: piece))
        }
    }

    // MARK: - State

    /// `rows`: the IDs of all recordings in the library.
    public func states(rows: Set<UUID>) throws -> [RecordingState] {
        try ids().sorted { $0.uuidString < $1.uuidString }.map { try state($0, rows: rows) }
    }

    /// Nil when nothing about it is here.
    public func state(of id: UUID, rows: Set<UUID>) throws -> RecordingState? { try knows(id) ? state(id, rows: rows) : nil }

    private func state(_ id: UUID, rows: Set<UUID>) throws -> RecordingState {
            guard var note = try? note(id) else { return RecordingState(id: id, place: RecordingState.Place.problem) }
            if note.deletedAt != nil { return RecordingState(id: id, place: RecordingState.Place.deleted) }
            if note.textOnlyAt != nil { return RecordingState(id: id, place: RecordingState.Place.textOnly) }
            let numbers = try self.numbers(of: id), good = goodParts(of: id, numbers)
            let place = note.done == nil && note.textRow != true ? RecordingState.Place.arriving : rows.contains(id) ? RecordingState.Place.library : RecordingState.Place.notInLibrary
            let hashes = try names(in: folder("originals", id)).filter(InboxName.isHash).sorted()
            for hash in hashes where !(note.whole ?? []).contains(hash) { checkWhole(id, hash) }
            note = (try? self.note(id)) ?? note
            let originals = try hashes.map { hash in
                let all = try pieces(id, hash)
                return RecordingState.Original(sha256: hash, missing: all.map { all in Array((0..<all.count).lazy.filter { all.files[$0] == nil }.prefix(Self.mostMissing)) } ?? [],
                                               isWhole: (note.whole ?? []).contains(hash) && all.map { $0.count > 0 && $0.files.count == $0.count } == true)
            }
            return RecordingState(id: id, place: place, missing: Self.missing(numbers, good: good), hasEnd: numbers.last.flatMap { good[$0] }?.header.end != nil,
                                  hasMoreSound: note.moreSound ?? false, originals: originals)
    }

    /// A part that went bad here is missing too: the iPhone may have the only good copy, and sends it again.
    private static func missing(_ numbers: [Int], good: [Int: GoodPart]) -> [Int] {
        guard let last = numbers.last else { return [] }
        return Array((0...last).lazy.filter { good[$0] == nil }.prefix(mostMissing))
    }

    private func goodParts(of id: UUID, _ numbers: [Int]) -> [Int: GoodPart] {
        let before = good[id] ?? [:]
        var all: [Int: GoodPart] = [:]
        for number in numbers {
            guard let facts = try? fm.attributesOfItem(atPath: partFile(id, number).path), let changed = facts[.modificationDate] as? Date,
                  let file = (facts[.systemFileNumber] as? NSNumber)?.uint64Value, let bytes = (facts[.size] as? NSNumber)?.uint64Value else { continue }
            if let old = before[number], old.file == file, old.bytes == bytes, old.changed == changed { all[number] = old; continue }
            guard let part = Self.part(partFile(id, number), of: id), part.header.number == number else { continue }
            all[number] = GoodPart(file: file, bytes: bytes, changed: changed, header: part.header, isReadable: part.isReadable)
        }
        good[id] = all
        return all
    }

    /// All recordings that have a file or a note here.
    func ids() throws -> Set<UUID> {
        var all = Set(try names(in: root.appendingPathComponent("notes")).filter { $0.hasSuffix(".json") }.compactMap { UUID(uuidString: String($0.dropLast(5))) })
        for kind in ["parts", "originals", "other-parts"] { all.formUnion(try names(in: root.appendingPathComponent(kind)).compactMap(UUID.init(uuidString:))) }
        return all
    }

    /// In order, also damaged ones.
    func numbers(of id: UUID) throws -> [Int] {
        try names(in: folder("parts", id)).filter { $0.hasSuffix(".part") }.compactMap { Int($0.dropLast(5)) }.sorted()
    }

    /// Nil when it is damaged.
    private nonisolated static func part(_ file: URL, of id: UUID) -> SoundPart? {
        guard let data = try? Data(contentsOf: file), let part = try? SoundPart(decoding: data), part.header.recording == id else { return nil }
        return part
    }

    /// A folder that is not there is empty. Every other problem is an error: it must not look like nothing.
    private func names(in folder: URL) throws -> [String] {
        do { return try fm.contentsOfDirectory(atPath: folder.path).filter { !$0.hasPrefix(".") } } catch where isMissing(error) { return [] }
    }

    /// Foundation gives the same error when a file is in the place of the inbox folder. That is not an empty inbox.
    private func isMissing(_ error: Error) -> Bool {
        guard let code = (error as? CocoaError)?.code, [.fileReadNoSuchFile, .fileNoSuchFile].contains(code) else { return false }
        var isFolder: ObjCBool = false
        return !fm.fileExists(atPath: root.path, isDirectory: &isFolder) || isFolder.boolValue
    }

    // MARK: - Notes

    /// Throws when it is there and cannot be read.
    func note(_ id: UUID) throws -> Note {
        if let note = notes[id] { return note }
        let data: Data
        do { data = try Data(contentsOf: noteFile(id)) } catch where isMissing(error) { return Note() }
        let note = try JSONDecoder().decode(Note.self, from: data)
        notes[id] = note
        return note
    }

    /// After this, the note is on the disk itself. After an error, the old one counts: what a person was told did not happen
    /// must not happen later.
    private func save(_ note: Note, for id: UUID) throws {
        let old = try? Data(contentsOf: noteFile(id))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var folders: Set<URL> = []
        notes[id] = nil
        try write(encoder.encode(note), to: noteFile(id), &folders)
        do {
            for folder in folders { try disk.handOver(folder) }
            try disk.writeOut(noteFile(id))
        } catch {
            if let old { try? old.write(to: noteFile(id), options: .atomic) } else { try? fm.removeItem(at: noteFile(id)) }
            throw error
        }
        notes[id] = note
    }

    // MARK: - Marks of a person

    public enum Mark: Sendable { case deleted, textOnly }

    /// Is there anything about this recording?
    public func knows(_ id: UUID) throws -> Bool { try ids().contains(id) }

    /// The first step of a deletion, also for a recording that did not arrive yet. After it, nothing of the recording is stored
    /// any more, and `InboxImport.finishMarks` completes the deletion also after a crash.
    /// False when it had the mark already. The time of the newest wish stays, so that `undo` does not take back that of another device.
    @discardableResult
    public func mark(_ id: UUID, as mark: Mark, at now: Date = Date()) throws -> Bool {
        var note = try note(id)
        switch mark {
        case .deleted:
            if let before = note.deletedAt {
                if now > before {
                    note.deletedAt = now
                    try save(note, for: id)
                }
                return false
            }
            note.deletedAt = now
        case .textOnly:
            guard !note.isMarked else { return false }
            note.textOnlyAt = now
        }
        try save(note, for: id)
        return true
    }

    /// Only for a deletion that did not happen. `at`: the time of its mark.
    func undo(_ mark: Mark, of id: UUID, at time: Date) throws {
        var note = try note(id)
        switch mark {
        case .deleted:
            guard note.deletedAt == time else { return }
            note.deletedAt = nil
        case .textOnly:
            guard note.textOnlyAt == time else { return }
            note.textOnlyAt = nil
        }
        try save(note, for: id)
    }

    /// Only for a person who imports a deleted file again on purpose.
    public func removeMark(_ id: UUID) throws {
        var note = try note(id)
        guard note.isMarked else { return }
        (note.deletedAt, note.textOnlyAt) = (nil, nil)
        try save(note, for: id)
    }

    /// Sound, originals and second copies of a recording with a mark. The note stays.
    public func removeFiles(of id: UUID) throws {
        var note = try note(id)
        guard note.isMarked else { throw Problem.notHere }
        good[id] = nil
        for kind in ["parts", "originals", "other-parts"] where fm.fileExists(atPath: folder(kind, id).path) { try fm.removeItem(at: folder(kind, id)) }
        for sound in [note.planned, note.done].compactMap({ $0 }) { try? fm.removeItem(at: libraryFolder.appendingPathComponent(sound.path)) }
        guard note.planned != nil || note.done != nil || note.whole != nil || note.textRow != nil else { return }
        (note.planned, note.done, note.whole, note.looked, note.moreSound, note.textRow) = (nil, nil, nil, nil, nil, nil)
        try save(note, for: id)
    }

    // MARK: - For the import

    /// What a recording is, from its parts.
    struct Contents: Sendable {
        /// Of the good ones. While a damaged one is there, the import looks again each time, so that it sees a repair.
        var numbers: [Int]
        var headers: [SoundPart.Header]
        /// Of the newest file, also a damaged one.
        var lastArrival: Date
        /// Nothing is missing before the end part.
        var isComplete: Bool
        /// False when a part has a codec that this app does not know.
        var isReadable: Bool
    }

    func contents(of id: UUID) throws -> Contents {
        let numbers = try numbers(of: id)
        let good = goodParts(of: id, numbers), parts = numbers.compactMap { good[$0] }
        let last = numbers.compactMap { try? fm.attributesOfItem(atPath: partFile(id, $0).path)[.modificationDate] as? Date }.max() ?? .distantPast
        let isComplete = Self.missing(numbers, good: good).isEmpty && parts.last?.header.end != nil
        return Contents(numbers: parts.map(\.header.number), headers: parts.map(\.header), lastArrival: last, isComplete: isComplete, isReadable: parts.allSatisfy(\.isReadable))
    }

    /// Before the row is made or changed.
    func plan(_ sound: Sound, for id: UUID, device: String, title: String) throws {
        var note = try note(id)
        guard !note.isMarked else { throw Problem.isDeleted }
        (note.planned, note.device, note.title) = (sound, device, note.title ?? title)
        try save(note, for: id)
    }

    /// After the row is saved. Throws `isDeleted` when a person deleted it meanwhile.
    func finishPlan(for id: UUID, looked: [Int]?) throws {
        var note = try note(id)
        guard !note.isMarked else { throw Problem.isDeleted }
        guard let planned = note.planned else { return }
        (note.done, note.planned, note.looked, note.moreSound) = (planned, nil, looked, nil)
        try save(note, for: id)
    }

    /// The import looked at these files and changed nothing.
    func noteLooked(_ numbers: [Int], moreSound: Bool, for id: UUID) throws {
        var note = try note(id)
        guard !note.isMarked, note.looked != numbers || (note.moreSound ?? false) != moreSound else { return }
        (note.looked, note.moreSound) = (numbers, moreSound ? true : nil)
        try save(note, for: id)
    }

    func noteWasPrivate(_ on: Bool, for id: UUID) throws {
        var note = try note(id)
        guard (note.wasPrivate ?? false) != on else { return }
        note.wasPrivate = on
        try save(note, for: id)
    }

    /// For a row that is gone without a mark. The next import makes it again.
    public func importAgain(_ id: UUID) throws {
        var note = try note(id)
        guard !note.isMarked else { throw Problem.isDeleted }
        guard !(try numbers(of: id)).isEmpty else { throw Problem.notHere }
        (note.planned, note.done, note.looked, note.moreSound, note.textRow) = (nil, nil, nil, nil, nil)
        try save(note, for: id)
    }

    /// Before (`isSaved` false) and after the row of a text without sound. Throws `isDeleted` when a person deleted it meanwhile.
    func noteTextRow(isSaved: Bool, device: String, for id: UUID) throws {
        var note = try note(id)
        guard !note.isMarked else { throw Problem.isDeleted }
        (note.textRow, note.device) = (isSaved, device)
        try save(note, for: id)
    }

    /// The file of a recording's sound. The same parts give the same name.
    static func path(for id: UUID, numbers: [Int]) -> String {
        "\(audioFolderName)/\(id.uuidString)-\(PendantPageLedger.sha256Hex(Data(numbers.map(String.init).joined(separator: ",").utf8)).prefix(12)).wav"
    }

    /// Not on the actor: a long recording takes a while, and the iPhone waits for its answers. Throws when one part cannot be
    /// read: the times in the row count all of them. After this, the file is on the disk itself.
    nonisolated func makeAudio(_ sound: Sound, of id: UUID) async throws {
        let folder = libraryFolder.appendingPathComponent(Self.folderName).appendingPathComponent("parts").appendingPathComponent(id.uuidString)
        let file = libraryFolder.appendingPathComponent(sound.path), disk = disk
        try await Task.detached(priority: .userInitiated) {
            let parts = sound.numbers.compactMap { Self.part(folder.appendingPathComponent(String(format: "%08d.part", $0)), of: id) }
            guard parts.count == sound.numbers.count, parts.allSatisfy(\.isReadable) else { throw Problem.notReadable }
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try SoundPartStore.write(parts, to: file)
            try disk.handOver(file)
            try disk.writeOut(file.deletingLastPathComponent())
        }.value
    }

    /// The sound of a recording in the library again, after it was removed to save space. `path` is that of its row.
    public func makeAudioAgain(of id: UUID, path: String) async throws {
        let note = try note(id)
        guard let sound = [note.done, note.planned].compactMap({ $0 }).first(where: { $0.path == path }) else { throw Problem.notHere }
        try await makeAudio(sound, of: id)
        // A person can delete it meanwhile. Then nothing names this file any more.
        guard let now = try? self.note(id), ![now.done, now.planned].contains(where: { $0?.path == path }) else { return }
        try? fm.removeItem(at: libraryFolder.appendingPathComponent(path))
        throw Problem.notHere
    }

    /// One time after the start of the app: sound files that a stop of the app left, and that nothing names. `rows`: the paths
    /// in the library.
    func removeLeftoverAudio(rows: Set<String>) throws {
        guard !lookedForLeftovers else { return }
        let named = try ids().reduce(into: rows) { all, id in
            let note = try note(id) // an unreadable note could name one
            all.formUnion([note.done, note.planned].compactMap { $0?.path })
        }
        let home = libraryFolder.appendingPathComponent(Self.audioFolderName)
        for name in try fm.fileExists(atPath: home.path) ? fm.contentsOfDirectory(atPath: home.path) : [] {
            // Only names that this app gives, and its unfinished files.
            guard name.wholeMatch(of: #/\.?[0-9A-F-]{36}-[0-9a-f]{12}\.wav(\.new)?/#) != nil, !named.contains("\(Self.audioFolderName)/\(name)") else { continue }
            try fm.removeItem(at: home.appendingPathComponent(name))
        }
        lookedForLeftovers = true
    }

    func removeAudio(_ path: String) { try? fm.removeItem(at: libraryFolder.appendingPathComponent(path)) }

    /// Before a note says that a row is there, or gone: a loss of power must not keep the note and lose the row.
    func flushLibrary() throws {
        let file = libraryFolder.appendingPathComponent("library.json")
        guard fm.fileExists(atPath: file.path) else { return }
        try disk.handOver(file)
        try disk.writeOut(libraryFolder)
    }

    /// The files that can be made again now: all their parts are here and good.
    public func removableAudio() throws -> Set<String> {
        Set(try ids().compactMap { id in
            guard let sound = try? note(id).done, let numbers = try? numbers(of: id) else { return nil }
            let good = goodParts(of: id, numbers)
            guard sound.numbers.allSatisfy({ good[$0] != nil }) else { return nil }
            return sound.path
        })
    }
}
