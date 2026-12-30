import Domain
import Foundation
import PendantKit

/// The sound that this iPhone recorded, and the inbox of the Mac: what waits, what the Mac says about each recording, and the
/// deletions on both sides. `Uploader` sends the sound. The parts stay here until a person deletes the recording.
@MainActor
final class SoundLink: ObservableObject {
    /// The names of the sources in `SoundUploads`.
    static let glasses = "glasses", imports = "imports", assistant = "assistant"
    private static let takesKey = "Phone.macTakesSound"

    @Published private(set) var progress: [UUID: RecordingOutbox.Progress] = [:]
    /// Nil until this Mac was asked. An older one has no inbox: then everything waits.
    @Published private(set) var macTakesSound: Bool?
    /// All that a person deleted here, for good. The library of the Mac can have them some time longer, and the copy of it on
    /// this iPhone until the next contact.
    @Published private(set) var deletedHere: Set<UUID> = []
    /// False when the list on the disk cannot be read: `deletedHere` can miss some.
    private(set) var knowsDeletions = true
    var note: (String) -> Void = { _ in }
    /// These have the mark of a deletion by a person on the Mac.
    var deletedOnTheMac: (Set<UUID>) async -> Void = { _ in }
    /// What the Mac said about all recordings. For the import of files, which has its own rows and its own copies.
    var statesCame: ([RecordingState]) async -> Void = { _ in }
    /// Something can wait now.
    var changed: () -> Void = {}

    /// All sound that goes to the Mac. An import of files adds its own.
    var sources: [String: SoundSource]
    private let outbox: RecordingOutbox
    private let deletionsFile: URL, deletedFile: URL
    private var deletions: SoundDeletions?
    private let settings: UserDefaults
    private var ids: [UUID] = []
    private var lastProblems: [String: String] = [:]

    init(parts: SoundPartStore, folder: URL, settings: UserDefaults = .standard, running: @escaping @MainActor () -> UUID?) {
        outbox = RecordingOutbox(parts: parts, notes: folder.appendingPathComponent("glasses-sent", isDirectory: true))
        sources = [Self.glasses: SoundSource(outbox: outbox, running: running)]
        deletionsFile = folder.appendingPathComponent("deleted-sounds.json")
        deletedFile = folder.appendingPathComponent("all-deleted-sounds.json")
        self.settings = settings
    }

    /// After the first unlock.
    func open() {
        macTakesSound = settings.object(forKey: Self.takesKey) as? Bool
        do {
            deletedHere.formUnion(try SoundDeletions(file: deletedFile).ids)
            knowsDeletions = true
        } catch {
            knowsDeletions = false
            note("the list of deleted sounds could not be read: \(ErrorKind.name(error))")
        }
    }

    private func setTakes(_ takes: Bool?) {
        guard macTakesSound != takes else { return }
        macTakesSound = takes
        settings.set(takes, forKey: Self.takesKey)
        if let takes { note("the Mac has an inbox for sound=\(takes)") }
    }

    /// Another Mac, perhaps.
    func linkChanged() { setTakes(nil) }
    func macHasNoInbox() { setTakes(false) }

    // MARK: What waits

    /// The recordings that ended, after each look at the disk.
    func take(_ ids: [UUID]) async {
        self.ids = ids
        await look()
        changed()
    }

    func look() async {
        var new: [UUID: RecordingOutbox.Progress] = [:]
        for id in ids { new[id] = try? await outbox.progress(of: id) }
        if new != progress { progress = new }
    }

    var waiting: Int { progress.values.count { $0.waiting > 0 } }
    var refused: Int { progress.values.count { $0.refused > 0 } }

    // MARK: The Mac

    /// First the deletions, then what the Mac has. Without a good answer, nothing changes here.
    func talk(_ client: MacClient) async {
        do {
            if let ids = try opened().ids.nonEmpty {
                guard try await client.deleteRecordings(ids) else { return setTakes(false) }
                try deletions?.confirmed(ids)
                note("deletions of sound taken by the Mac=\(ids.count)")
            }
            lastProblems["deletions"] = nil
        } catch { failed("deletions", error) }
        do {
            guard let states = try await client.recordingStates() else { return setTakes(false) }
            for source in sources.values { try await source.outbox.apply(states) }
            // Only these two places are the wish of a person. A recording that the Mac does not have is no reason to delete it.
            let gone = Set(states.filter { [RecordingState.Place.deleted, RecordingState.Place.textOnly].contains($0.place) }.map(\.id))
            if !gone.isEmpty { await deletedOnTheMac(gone) }
            await statesCame(states)
            lastProblems["states"] = nil
            setTakes(true)
        } catch { return failed("states", error) }
        await look()
        changed()
    }

    /// The same problem comes at each contact.
    private func failed(_ what: String, _ error: any Error) {
        let text = "sound \(what) not exchanged: \((error as? MacError).map { "\($0)" } ?? ErrorKind.name(error))"
        if text != lastProblems[what] { note(text) }
        lastProblems[what] = text
    }

    /// Its row on the Mac is gone, and nobody deleted it. Gives back what is wrong, or nil.
    func importAgain(_ id: UUID, _ client: MacClient) async -> String? {
        do {
            guard try await client.importAgain([id]) else { return Self.update }
            await talk(client)
            return nil
        } catch { return (error as? MacError)?.text ?? "That did not work. Try again." }
    }

    // MARK: Deletions here

    private func opened() throws -> SoundDeletions {
        if let deletions { return deletions }
        let new = try SoundDeletions(file: deletionsFile)
        deletions = new
        return new
    }

    /// Before the sound goes. After an error, the sound must stay: the Mac would bring it back.
    func willDelete(_ id: UUID) throws {
        _ = try opened()
        try deletions?.add(id)
        deletedHere.insert(id)
        do {
            var all = try SoundDeletions(file: deletedFile)
            try all.add(id)
        } catch { note("the list of deleted sounds could not be written: \(ErrorKind.name(error))") }
    }

    /// The Mac made its recording from exactly these parts, so the times of its text are those of the sound here.
    static func fits(_ audio: TimeInterval, _ recording: LibraryRecording) -> Bool {
        recording.clockAnchors.last.map { abs($0.audioOffset - audio) < 0.01 } ?? false
    }

    // MARK: Texts

    static let update = "Update Chinwaggle on your Mac. Then this recording can go there."

    /// For the row in the list, when it is more important than the draft.
    static func line(_ progress: RecordingOutbox.Progress?) -> String? {
        if progress?.place == RecordingState.Place.notInLibrary { return "Not in the library of the Mac" }
        if let refused = progress?.refused, refused > 0 { return "The Mac did not take all of it" }
        return nil
    }

    /// For the page of the recording: where its sound is.
    static func place(_ progress: RecordingOutbox.Progress?, hasLink: Bool, macTakesSound: Bool?) -> String {
        guard hasLink else { return "The sound and the text are only on this iPhone." }
        if macTakesSound == false { return "Only on this iPhone. \(update)" }
        // Nil: another Mac, perhaps, and what is confirmed is of the one before.
        guard macTakesSound != nil, let progress else { return "The sound waits for the Mac." }
        if progress.place == RecordingState.Place.notInLibrary { return "This recording is not in the library of the Mac any more. Its sound is on this iPhone." }
        if progress.refused > 0 { return "The Mac did not take \(progress.refused) \(progress.refused == 1 ? "part" : "parts") of the sound. All of it stays on this iPhone." }
        return progress.waiting > 0 ? "The sound waits for the Mac." : "The Mac has the sound. The recording comes here with its text."
    }
}

private extension Set {
    var nonEmpty: Self? { isEmpty ? nil : self }
}
