import Domain
import Foundation

/// What became of a delete that the iPhone asked for.
public enum PhoneDeleteOutcome: Equatable, Sendable {
    /// With a message when not everything went, such as pages that stay.
    case done(String?)
    case failed(String)
    /// Somebody changed the recording meanwhile. Nothing was deleted.
    case changed

    public init(isDone: Bool, message: String?) { self = isDone ? .done(message) : .failed(message ?? "The Mac could not delete the recording.") }
}

/// Puts the changes from the iPhone into the library, each of them one time. `phone-changes.json` in the library folder
/// holds which ones are done, when a person changed a title or a name on the Mac, and which changes of a recording came
/// from the iPhone itself.
public actor PhoneChangeLog {
    private struct Stored: Codable, Equatable {
        /// From one `updatedAt` of a recording to the next.
        struct Step: Codable, Equatable { var before: Date, after: Date, at: Date }
        var version = 1
        var applied: [String: Date] = [:]
        var macEdits: [String: Date] = [:]
        var steps: [String: [Step]] = [:]
        // Newer than the first version of the file.
        var generatedTitles: [String: String]?
        /// A person changed something on the Mac that nothing in the recording shows.
        var otherEdits: [String: Date]?
    }

    public static let fileName = "phone-changes.json"
    /// Longer than the iPhone can keep a change that it could not send.
    private static let kept: TimeInterval = 400 * 86_400

    private let libraryFolder: URL
    private let store: LocalLibraryStore
    private let disk: DiskFlush
    private let file: GuardedFile
    private let line = OneAtATime()
    private var stored: Stored

    public init(store: LocalLibraryStore, libraryFolder: URL) { self.init(store: store, libraryFolder: libraryFolder, disk: .disk) }

    init(store: LocalLibraryStore, libraryFolder: URL, disk: DiskFlush) {
        self.store = store
        self.libraryFolder = libraryFolder
        self.disk = disk
        var read = Stored()
        file = GuardedFile(libraryFolder.appendingPathComponent(Self.fileName)) { read = try PhoneLink.decoder.decode(Stored.self, from: $0) }
        stored = read
    }

    /// A person changed these on the Mac just now. Then the newer of two titles or names wins.
    public func noteMacEdits(_ fields: [PhoneMerge.Field], of recordingID: UUID, at now: Date = Date()) {
        var new = stored
        for field in fields { new.macEdits["\(recordingID.uuidString) \(field.key)"] = now }
        // Without the note the iPhone's value wins and the Mac's goes into the notes. Nothing is lost.
        try? save(new, now: now)
    }

    /// Call this before the change is made, so that the row is never taken for one that nobody changed.
    public func noteOtherMacEdit(of recordingID: UUID, at now: Date = Date()) {
        var new = stored
        new.otherEdits = (new.otherEdits ?? [:]).merging([recordingID.uuidString: now]) { $1 }
        try? save(new, now: now)
    }

    /// A summary gave the recording this title. Any other title is one that a person typed.
    public func noteGeneratedTitle(_ title: String, of recordingID: UUID) {
        var new = stored
        new.generatedTitles = (new.generatedTitles ?? [:]).merging([recordingID.uuidString: title]) { $1 }
        try? save(new, now: Date())
    }

    /// Nil when a person changed the recording, here or on the iPhone. Otherwise the title from its summary, or "".
    func generatedTitleIfUntouched(_ id: UUID) -> String? {
        let key = id.uuidString
        guard stored.steps[key] == nil, stored.otherEdits?[key] == nil, !stored.macEdits.keys.contains(where: { $0.hasPrefix(key + " ") }) else { return nil }
        return stored.generatedTitles?[key] ?? ""
    }

    /// The recording that has the audio of a merged one now.
    private func holder(of id: UUID, in recordings: [LibraryRecording]) throws -> LibraryRecording? {
        MergedRecordings.holder(of: id, in: recordings, entries: try MergedRecordings(root: libraryFolder).entries)
    }

    /// `delete` removes the recording with its audio and pages.
    /// Throws when the library cannot be read: then the iPhone must keep everything and try again.
    public func apply(_ changes: [PhoneChange], now: Date = Date(),
                      delete: @escaping @Sendable (LibraryRecording) async -> PhoneDeleteOutcome) async throws -> [ChangeAnswer] {
        try await line.run {
            var answers: [ChangeAnswer] = []
            for change in changes { answers.append(try await self.apply(change, now: now, delete: delete)) }
            return answers
        }
    }

    private func apply(_ change: PhoneChange, now: Date, delete: @Sendable (LibraryRecording) async -> PhoneDeleteOutcome) async throws -> ChangeAnswer {
        if stored.applied[change.id.uuidString] != nil { return ChangeAnswer(id: change.id, result: .alreadyApplied) }
        // From the file: the store answers with what it had before when the file cannot be read.
        let library = try LocalLibraryStore.readOnlyLibrary(in: libraryFolder)
        // No file at all is not the same as a library without this recording.
        guard let library else { throw LocalLibraryStoreError.corruptStore }
        let own = library.recordings.first { $0.id == change.recordingID }
        var other: LibraryRecording?
        if own == nil {
            do { other = try holder(of: change.recordingID, in: library.recordings) } catch {
                return ChangeAnswer(id: change.id, result: .failed, message: "The list of merged recordings could not be read.")
            }
        }
        guard let before = own ?? other else {
            guard case .delete = change.edit else { return ChangeAnswer(id: change.id, result: .notFound) }
            return ChangeAnswer(id: change.id, result: .alreadyApplied)
        }
        let isMerged = own == nil
        var message = isMerged ? Self.partMessage(of: before) : nil
        var result = ChangeResult.applied
        var step: Stored.Step?
        do {
            if case .delete(let seen, _) = change.edit {
                // To delete the other one too was not asked. A row can wait to be removed: its audio is in the other one already.
                var holder = other
                if let own, MergedRecordings.isMergedAway(own, entries: try MergedRecordings(root: libraryFolder).entries) {
                    holder = try self.holder(of: own.id, in: library.recordings)
                }
                if let holder {
                    return ChangeAnswer(id: change.id, result: .needsDecision, message: Self.partMessage(of: holder) + " Delete that one if you want this audio to go.")
                }
                guard isCurrent(seen, of: before) else {
                    return ChangeAnswer(id: change.id, result: .needsDecision, message: Self.changedMessage)
                }
                switch await delete(before) {
                case .done(let text): (message, result) = (text, text == nil ? .applied : .merged) // the iPhone shows a message only with `merged`
                case .failed(let problem): return ChangeAnswer(id: change.id, result: .failed, message: problem)
                case .changed: return ChangeAnswer(id: change.id, result: .needsDecision, message: Self.changedMessage)
                }
                // Without this list the audio would come back.
                let list = libraryFolder.appendingPathComponent(DeletedEncounterRegistry.fileName)
                if FileManager.default.fileExists(atPath: list.path) { try disk.writeOut(list) }
            } else {
                let macEditedAt = Self.field(of: change.edit).flatMap { stored.macEdits["\(before.id.uuidString) \($0.key)"] }
                let merged = Merged(), seen = change.seenUpdatedAt.map { newest(after: $0, of: before.id) }
                let after = try await store.update(id: before.id) {
                    merged.before = $0.updatedAt // not from `before`: the Mac may have changed it since
                    merged.result = isMerged ? PhoneMerge.applyToHolder(change, &$0) : PhoneMerge.apply(change, to: &$0, macEditedAt: macEditedAt, mayShare: seen.map($0.isVersion) ?? false)
                }
                result = merged.result
                if !isMerged, case .tags(let added, _) = change.edit, added.contains(where: PrivateMark.isMark) { try await store.markHolder(of: before.id, root: libraryFolder) }
                if !isMerged, result == .merged, case .tags = change.edit { message = Self.staysPrivateMessage }
                step = .init(before: merged.before, after: after.updatedAt, at: now)
            }
            // The iPhone forgets the change after the answer, so it must be on the disk before.
            try disk.writeOut(libraryFolder.appendingPathComponent("library.json"))
            try disk.writeOut(libraryFolder)
            if result != .failed {
                var new = stored
                new.applied[change.id.uuidString] = now
                if let step { new.steps[before.id.uuidString, default: []].append(step) }
                try save(new, now: now)
            }
        } catch LocalLibraryStoreError.corruptStore {
            throw LocalLibraryStoreError.corruptStore
        } catch LocalLibraryStoreError.recordingNotFound {
            return ChangeAnswer(id: change.id, result: .notFound)
        } catch {
            // Doing it again does no harm.
            return ChangeAnswer(id: change.id, result: .failed, message: "The Mac could not save the change.")
        }
        return ChangeAnswer(id: change.id, result: result, message: message)
    }

    private static func partMessage(of holder: LibraryRecording) -> String { "This recording is a part of “\(holder.title)” now." }
    private static let changedMessage = "This recording changed on the Mac since you saw it."

    private static let staysPrivateMessage = "This recording changed on the Mac since you saw it, so it stays Private. To share it, turn Private off again."

    private final class Merged: @unchecked Sendable { var result = ChangeResult.failed, before = Date.distantPast }

    /// True when nothing but the iPhone's own changes happened to the recording since the iPhone saw it.
    private func isCurrent(_ seen: Date, of recording: LibraryRecording) -> Bool { recording.isVersion(of: newest(after: seen, of: recording.id)) }

    /// The version that the iPhone's own changes made of the one it saw.
    private func newest(after seen: Date, of id: UUID) -> Date {
        func same(_ a: Date, _ b: Date) -> Bool { abs(a.timeIntervalSince(b)) < 0.0001 }
        var time = seen
        for step in stored.steps[id.uuidString] ?? [] where same(step.before, time) { time = step.after }
        return time
    }

    private static func field(of edit: PhoneEdit) -> PhoneMerge.Field? {
        switch edit {
        case .title: .title
        case .speakerName(let label, _, _): .speaker(label)
        default: nil
        }
    }

    private func save(_ new: Stored, now: Date) throws {
        var new = new
        let limit = now.addingTimeInterval(-Self.kept)
        new.applied = new.applied.filter { $0.value > limit }
        new.macEdits = new.macEdits.filter { $0.value > limit }
        new.otherEdits = new.otherEdits?.filter { $0.value > limit }
        new.steps = new.steps.mapValues { $0.filter { $0.at > limit } }.filter { !$0.value.isEmpty }
        try file.write(PhoneLink.encoder.encode(new))
        try disk.writeOut(file.url)
        stored = new
    }
}
