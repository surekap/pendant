import Domain
import Foundation

/// Makes recordings in the library from what is in the inbox. All devices go the same way. Doing it again does no harm, also
/// after a crash at any place: the note of a recording has the plan before the row changes.
///
/// Run it one time at a time, and never next to a deletion (`LibraryController` does that).
public struct InboxImport: Sendable {
    /// Without news for this time, the Mac imports what it has. The iPhone can be lost.
    public static let quiet: TimeInterval = 24 * 3_600

    let inbox: RecordingInbox
    let store: LocalLibraryStore
    let log: PhoneChangeLog

    public init(inbox: RecordingInbox, store: LocalLibraryStore, log: PhoneChangeLog) { (self.inbox, self.store, self.log) = (inbox, store, log) }

    public struct Result: Equatable, Sendable {
        public var created: [UUID] = []
        /// They got more sound.
        public var changed: [UUID] = []
        /// Sound files that no row uses any more, in the library folder.
        public var oldAudio: [String] = []
        /// When an incomplete recording may be imported, or one that a person changed just now.
        public var nextLook: Date?
        /// Recordings that could not be looked at or saved. Try again later.
        public var failed = 0
    }

    private enum Changed: Error { case meanwhile }

    /// Nothing is imported when the library cannot be read: then a row that is there would look like one that is not.
    private func rows() throws -> [UUID: LibraryRecording]? {
        try LocalLibraryStore.readOnlyLibrary(in: inbox.libraryFolder).map { Dictionary(uniqueKeysWithValues: $0.recordings.map { ($0.id, $0) }) }
    }

    public func run(now: Date = Date()) async -> Result {
        var result = Result()
        let ids: [UUID], rows: [UUID: LibraryRecording]
        do {
            ids = try await inbox.ids().sorted { $0.uuidString < $1.uuidString }
            let read = try self.rows()
            rows = read ?? [:]
            for id in ids where read == nil {
                // Something was imported before, so this is not a new library: its file is gone.
                if let note = try? await inbox.note(id), note.done != nil || note.textRow == true { throw LocalLibraryStoreError.corruptStore }
            }
        } catch { return Result(failed: 1) }
        try? await inbox.removeLeftoverAudio(rows: Set(rows.values.compactMap(\.mediaRelativePath)))
        for id in ids {
            do { try await look(at: id, row: rows[id], now: now, &result) } catch { result.failed += 1 }
        }
        return result
    }

    private func look(at id: UUID, row: LibraryRecording?, now: Date, _ result: inout Result) async throws {
        var note = try await inbox.note(id)
        if note.isMarked { return try await finishMark(note, id, row) }
        // The iPhone sends the IDs. A row that was not made from here stays as it is, whatever comes.
        if let row, !Self.isOurs(row, note) { return }
        if let planned = note.planned, row?.mediaRelativePath == planned.path {
            try await inbox.finishPlan(for: id, looked: nil) // the app stopped between the row and the note
            note = try await inbox.note(id)
        }
        if let row {
            try await inbox.noteWasPrivate(row.isPrivate, for: id)
            if row.device == nil, let device = note.device { _ = try await store.update(id: id) { $0.device = $0.device ?? device } }
        }
        let numbers = try await inbox.numbers(of: id)
        guard !numbers.isEmpty, note.looked != numbers else { return }
        // The row is gone without a mark: an older app deleted it. It does not come back by itself.
        if row == nil, note.done != nil || note.textRow == true { return }
        let contents = try await inbox.contents(of: id)
        guard contents.isReadable else { return }
        if note.textRow == true { return } // it never changes
        if contents.isComplete, contents.headers.count == 1, let only = contents.headers.first, only.samples == 0, let session = only.session {
            if row == nil {
                try await inbox.noteTextRow(isSaved: false, device: only.deviceName, for: id)
                try await store.create(Self.row(id, session, only, note))
                result.created.append(id)
            }
            try await inbox.flushLibrary()
            // A person can delete it from the iPhone while its row is made.
            do { try await inbox.noteTextRow(isSaved: true, device: only.deviceName, for: id) } catch RecordingInbox.Problem.isDeleted {
                try await finishMark(try await inbox.note(id), id, await store.recording(id: id))
            }
            return
        }
        let sound = contents.headers.filter { $0.samples > 0 }
        guard let first = sound.first else { return }
        if !contents.isComplete, now.timeIntervalSince(contents.lastArrival) < Self.quiet {
            result.nextLook = min(result.nextLook ?? .distantFuture, contents.lastArrival.addingTimeInterval(Self.quiet))
            return
        }
        let new = RecordingInbox.Sound(numbers: sound.map(\.number), path: RecordingInbox.path(for: id, numbers: sound.map(\.number)))
        guard let row else {
            try await create(id, first, sound, new, note, contents.numbers)
            result.created.append(id)
            return
        }
        // Without audio there is nothing to repair: an older app deleted it and kept the text.
        guard row.mediaRelativePath != nil, Set(new.numbers).isStrictSuperset(of: note.done?.numbers ?? []) else {
            return try await inbox.noteLooked(contents.numbers, moreSound: note.moreSound ?? false, for: id)
        }
        let title = await log.generatedTitleIfUntouched(id)
        guard let title, row.isAsImported(generatedTitle: title, firstTitle: note.title ?? "") else {
            return try await inbox.noteLooked(contents.numbers, moreSound: true, for: id)
        }
        do { try await change(row, sound, new, looked: contents.numbers) } catch Changed.meanwhile {
            result.nextLook = min(result.nextLook ?? .distantFuture, now.addingTimeInterval(60))
            return
        }
        result.changed.append(id)
        if let old = row.mediaRelativePath, old != new.path { result.oldAudio.append(old) }
    }

    private func create(_ id: UUID, _ first: SoundPart.Header, _ sound: [SoundPart.Header], _ new: RecordingInbox.Sound, _ note: RecordingInbox.Note, _ looked: [Int]) async throws {
        let device = first.deviceName, title = FileTitle.title(of: first.original?.name) ?? LibraryRecording.firstTitle(device: device)
        try await inbox.makeAudio(new, of: id)
        try await plan(new, for: id, device: device, title: title)
        let clock = Self.clock(sound)
        var recording = LibraryRecording(id: id, title: title, source: .imported, mediaRelativePath: new.path, startedAt: first.start.wall, endedAt: clock.last?.wallTime,
                                         processingState: .captured, clockAnchors: clock, audioChangedAt: Date(), device: device)
        if note.wasPrivate == true { recording.setPrivate(true) }
        try await store.create(recording)
        try await finish(id, looked)
    }

    /// Questions and answers as a recording that is ready. It is private from the start: an answer can repeat words of a recording
    /// that becomes private later, or of a mail.
    static func row(_ id: UUID, _ session: SoundPart.SessionText, _ header: SoundPart.Header, _ note: RecordingInbox.Note) -> LibraryRecording {
        let start = session.lines.first?.at ?? header.start.wall
        let times = session.lines.map { max(0, $0.at.timeIntervalSince(start)) }
        let lines = session.lines.enumerated().map { place, line in
            TranscriptSegment(startTime: times[place], endTime: place + 1 < times.count ? times[place + 1] : times[place], text: line.text, speaker: line.isQuestion ? "Me" : "Assistant")
        }
        var row = LibraryRecording(id: id, title: session.title, source: .imported, startedAt: start, endedAt: session.lines.last?.at ?? start, processingState: .ready, transcriptSegments: lines,
                                   speakerNames: ["Me": "Me", "Assistant": session.service], skipTranscription: true, device: header.deviceName)
        if note.wasPrivate != false { row.setPrivate(true) }
        return row
    }

    /// Without a plan, nothing would name the sound file that was just made.
    private func plan(_ new: RecordingInbox.Sound, for id: UUID, device: String, title: String) async throws {
        do { try await inbox.plan(new, for: id, device: device, title: title) } catch {
            if await store.recording(id: id)?.mediaRelativePath != new.path { await inbox.removeAudio(new.path) }
            throw error
        }
    }

    /// A person can delete a recording from the iPhone while its row is made.
    private func finish(_ id: UUID, _ looked: [Int]) async throws {
        try await inbox.flushLibrary()
        do { try await inbox.finishPlan(for: id, looked: looked) } catch RecordingInbox.Problem.isDeleted {
            try await finishMark(try await inbox.note(id), id, await store.recording(id: id))
        }
    }

    /// `row` as it was looked at. With `meanwhile` nothing changed.
    private func change(_ row: LibraryRecording, _ sound: [SoundPart.Header], _ new: RecordingInbox.Sound, looked: [Int]) async throws {
        let note = try await inbox.note(row.id), clock = Self.clock(sound)
        let grew = note.done.map { new.numbers.starts(with: $0.numbers) } ?? false
        try await inbox.makeAudio(new, of: row.id)
        try await plan(new, for: row.id, device: note.device ?? row.deviceName, title: note.title ?? row.title)
        try await store.update(ids: [row.id]) { all in
            guard all[0].isVersion(of: row.updatedAt) else { throw Changed.meanwhile }
            let old = all[0].clockAnchors
            all[0].mediaRelativePath = new.path
            all[0].markAudioChanged()
            (all[0].startedAt, all[0].endedAt, all[0].clockAnchors) = (sound[0].start.wall, clock.last?.wallTime, clock)
            // When the sound only grew at its end, the text of the first part is still right. The numbers say it exactly:
            // `ClockAnchor.extends` does not see a part of less than a second.
            if !grew || all[0].transcriptSegments.isEmpty {
                all[0].transcribedThrough = nil
                all[0].transcriptSegments = ClockAnchor.move(all[0].transcriptSegments, from: old, to: clock)
                all[0].englishSegments = ClockAnchor.move(all[0].englishSegments, from: old, to: clock)
            }
        }
        try await finish(row.id, looked)
    }

    /// "Make the text again": a person wants the late sound in a recording that they changed. Their notes, names and marks stay.
    /// Returns the sound file that is not used any more.
    public func addMoreSound(to id: UUID) async throws -> String? {
        guard let row = await store.recording(id: id) else { throw LocalLibraryStoreError.recordingNotFound(id) }
        let contents = try await inbox.contents(of: id), sound = contents.headers.filter { $0.samples > 0 }
        // A part of the present sound that went bad would be lost.
        let present = try await inbox.note(id).done?.numbers ?? []
        guard contents.isReadable, !sound.isEmpty, Set(present).isSubset(of: sound.map(\.number)) else { throw RecordingInbox.Problem.notReadable }
        let new = RecordingInbox.Sound(numbers: sound.map(\.number), path: RecordingInbox.path(for: id, numbers: sound.map(\.number)))
        try await change(row, sound, new, looked: contents.numbers)
        return row.mediaRelativePath == new.path ? nil : row.mediaRelativePath
    }

    private static func isOurs(_ row: LibraryRecording, _ note: RecordingInbox.Note) -> Bool {
        guard case .imported = row.source else { return false }
        // Only the import makes such a path. After a loss of power, a row can be back that the note does not know any more.
        if row.mediaRelativePath?.hasPrefix("\(RecordingInbox.audioFolderName)/\(row.id.uuidString)-") == true { return true }
        // Without its sound, the note of a deletion says only that there was one.
        if note.done != nil || note.textRow != nil || (note.textOnlyAt != nil && row.mediaRelativePath == nil) { return true }
        return note.planned != nil && note.planned?.path == row.mediaRelativePath
    }

    /// For a row that an older app deleted. Asking again does no harm: the answer to the first request can be lost.
    public func importAgain(_ id: UUID) async throws {
        guard await store.recording(id: id) == nil else { return }
        try await inbox.importAgain(id)
    }

    // MARK: - Deletions on the Mac

    public struct Deletion: Equatable, Sendable {
        /// The recordings that got the mark now.
        public var marked: Set<UUID> = []
        /// No mark could be saved. Do not delete them: late parts would bring them back.
        public var failed: Set<UUID> = []
        var mark = RecordingInbox.Mark.deleted
        var time = Date.distantPast
        init(marked: Set<UUID> = [], failed: Set<UUID> = [], mark: RecordingInbox.Mark = .deleted, time: Date = .distantPast) {
            (self.marked, self.failed, self.mark, self.time) = (marked, failed, mark, time)
        }
    }

    /// Before the rows, or their audio, are deleted. `ids` can have recordings that are not from the inbox.
    public func beginDeletion(_ ids: [UUID], as mark: RecordingInbox.Mark) async -> Deletion {
        var deletion = Deletion(mark: mark, time: Date())
        guard let known = try? await inbox.ids() else { return Deletion(failed: Set(ids), mark: mark) }
        for id in ids where known.contains(id) {
            do { if try await inbox.mark(id, as: mark, at: deletion.time) { deletion.marked.insert(id) } } catch { deletion.failed.insert(id) }
        }
        return deletion
    }

    /// `done`: what is really deleted. The others are as before. If the app stops before this, `run` deletes all that has a mark.
    /// Returns those that keep the mark because the disk took no change: `run` deletes them later. Tell the person.
    @discardableResult
    public func endDeletion(_ deletion: Deletion, done: [UUID]) async -> Set<UUID> {
        var left: Set<UUID> = []
        let isSaved = (try? await inbox.flushLibrary()) != nil
        for id in deletion.marked {
            if done.contains(id) {
                if isSaved { try? await inbox.removeFiles(of: id) } // otherwise `run` does it
            } else {
                do { try await inbox.undo(deletion.mark, of: id, at: deletion.time) } catch { left.insert(id) }
            }
        }
        return left
    }

    /// Completes what a person asked for, also after a crash: first the row, then the sound.
    private func finishMark(_ note: RecordingInbox.Note, _ id: UUID, _ row: LibraryRecording?) async throws {
        if let row, Self.isOurs(row, note), note.deletedAt != nil || row.mediaRelativePath != nil {
            do {
                if note.deletedAt != nil { try await store.delete(id: id) } else { try await store.removeMedia(id: id) }
            } catch LocalLibraryStoreError.recordingNotFound {} catch LocalLibraryStoreError.mediaCleanupPending {
                // The library has the deletion. Only the staged copy of the sound waits, and the store removes it later.
            }
            try await inbox.flushLibrary()
        }
        try await inbox.removeFiles(of: id)
    }

    /// The place of each part in the sound, and its time. The last one is the end of the sound, so that the length is right.
    static func clock(_ sound: [SoundPart.Header]) -> [ClockAnchor] {
        var samples = 0
        var all = sound.map { part in
            defer { samples += part.samples }
            return ClockAnchor(audioOffset: Double(samples) / Double(OpusDecoder.sampleRate), wallTime: part.start.wall)
        }
        if let last = sound.last { all.append(ClockAnchor(audioOffset: Double(samples) / Double(OpusDecoder.sampleRate), wallTime: last.start.wall.addingTimeInterval(last.seconds))) }
        return all
    }
}

/// A title from the name of a file, when a person gave it one. "REC_0012" or a date says nothing.
enum FileTitle {
    static func title(of name: String?) -> String? {
        guard let name else { return nil }
        let text = (name as NSString).deletingPathExtension.replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        let words: [Substring] = text.split(whereSeparator: { !$0.isLetter }).filter { $0.count >= 3 }
        let empty: Set<String> = ["recording", "audio", "voice", "note", "new", "plaud", "file", "memo", "export",
                                  "jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]
        return words.filter { !empty.contains($0.lowercased()) }.count >= 2 ? String(text.prefix(200)) : nil
    }
}
