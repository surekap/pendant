import Domain
import Foundation
import PendantKit
import UIKit

/// The library of the Mac on the iPhone: the saved copy, the edits that are on their way, and the recordings that the Mac
/// does not know yet. A problem is always shown as a problem, never as an empty library.
@MainActor
final class LibraryStore: ObservableObject {
    static let libraryFile = "library.json", changesFile = "changes.json", draftsFile = "drafts.json"
    static let dateKey = "Phone.libraryDate"
    /// On the screen, the app looks for news so often.
    static let pause: TimeInterval = 60

    /// With the edits of the iPhone, the newest first.
    @Published private(set) var recordings: [LibraryRecording] = []
    @Published private(set) var local: [LocalRecording] = []
    @Published private(set) var changes: ChangeQueue?
    /// When the Mac last said that this is its library.
    @Published private(set) var date = UserDefaults.standard.object(forKey: dateKey) as? Date
    @Published private(set) var problem: MacError?
    /// The saved copy or the list of edits on this iPhone cannot be read or written.
    @Published private(set) var fileProblem: String?
    @Published private(set) var isRefreshing = false
    /// False until a library of the Mac was here one time.
    var hasLibrary: Bool { snapshot != nil }
    /// Also of a recording that the person just deleted here, until the Mac's next library.
    var idsOfTheMac: Set<UUID> { Set((snapshot?.recordings ?? []).map(\.id)) }
    /// Without the edits of the iPhone. Nil when no library is here.
    var ofTheMac: [LibraryRecording]? { snapshot?.recordings }
    var importedPages: [String: Int] { snapshot?.importedPages ?? [:] }

    var link: PhoneLinkCode?
    var note: (String) -> Void = { _ in }
    /// The person deleted this recording. The Mac can still ask about it.
    var deleted: (LibraryRecording) -> Void = { _ in }
    /// The library or the local recordings were looked at again.
    var looked: () -> Void = {}
    /// The rows changed: a new library, or an edit.
    var showed: () -> Void = {}
    /// Comes before each new library, so that both fit together. It must handle its own errors.
    var beforeLibrary: (MacClient) async -> Void = { _ in }
    /// The tests give another one.
    var makeClient: (PhoneLinkCode) -> MacClient = { MacClient($0) }

    private var snapshot: LibrarySnapshot?
    private var folder: URL?
    private var mustRefreshAgain = false
    private var lastRefresh: Date?
    private var pagesCame = false
    private let finder = LocalRecordings()
    private var ledger: PendantPageLedger?
    private var isFinding = false, mustFindAgain = false

    // MARK: The files

    func open(folder: URL) {
        self.folder = folder
        do {
            changes = try ChangeQueue(file: folder.appendingPathComponent(Self.changesFile))
        } catch {
            note("the list of edits could not be read: \(ErrorKind.name(error))")
            fileProblem = "The edits that wait for the Mac cannot be read. They are still on this iPhone, but you cannot edit now."
        }
        openDrafts(folder.appendingPathComponent(Self.draftsFile))
        let file = folder.appendingPathComponent(Self.libraryFile)
        guard FileManager.default.fileExists(atPath: file.path) else { return show() }
        Task {
            do {
                let saved = try await Task.detached { try PhoneLink.decoder.decode(LibrarySnapshot.self, from: Data(contentsOf: file)) }.value
                if snapshot == nil { snapshot = saved }
            } catch {
                note("the saved library could not be read: \(ErrorKind.name(error))")
                if snapshot == nil { fileProblem = fileProblem ?? "The saved library cannot be read. It comes again from the Mac." }
            }
            show()
            find()
        }
    }

    private func show() {
        recordings = (snapshot?.recordings ?? []).compactMap { changes?.shown($0) ?? (changes == nil ? $0 : nil) }.sorted { $0.startedAt > $1.startedAt }
        showed()
    }

    func recording(_ id: UUID) -> LibraryRecording? { recordings.first { $0.id == id } }

    // MARK: The Mac

    func refreshIfDue() {
        guard link != nil, hasLibrary || problem != nil else { return }
        if let lastRefresh, abs(lastRefresh.timeIntervalSinceNow) < Self.pause { return }
        refresh()
    }

    /// New audio is on the Mac: it will import it soon.
    func macGotPages() { pagesCame = true }

    func refresh() {
        guard link != nil else { return }
        guard !isRefreshing else { mustRefreshAgain = true; return }
        isRefreshing = true
        Task {
            repeat {
                mustRefreshAgain = false
                await talk()
            } while mustRefreshAgain
            isRefreshing = false
        }
    }

    /// Sends the edits, and gets the library after them. The Mac saves its library before it answers, so a library that was
    /// asked for after the answers has the edits.
    private func talk() async {
        guard let link, let folder else { return }
        let client = makeClient(link)
        lastRefresh = .now
        var tried: Set<UUID> = [], canSend = true
        do {
            repeat {
                // An edit that the Mac does not take must never keep the library away.
                if canSend { canSend = await sendEdits(client, &tried) }
                await beforeLibrary(client)
                let done = changes?.doneIDs ?? []
                let known = snapshot?.revision, answer = try await client.library(revision: known)
                if snapshot?.revision != known {
                    // A library came by itself meanwhile (`libraryCame`), and this answer can be older.
                    // It counts for nothing, not even for the edits that it has.
                    mustRefreshAgain = true
                    return show()
                }
                if let (new, data) = answer {
                    // It counts as received only when it is on the disk. No wait here: another library could come in it.
                    try data.write(to: folder.appendingPathComponent(Self.libraryFile), options: .atomic)
                    (snapshot, date) = (new, .now)
                    note("library came recordings=\(new.recordings.count)")
                }
                try changes?.libraryCame(after: done)
                show()
            } while canSend && (changes?.next() ?? []).contains { !tried.contains($0.id) }
            (date, problem) = (.now, nil)
            if changes != nil { fileProblem = nil }
            UserDefaults.standard.set(date, forKey: Self.dateKey)
            find()
        } catch let error as MacError {
            if problem != error { note("library not refreshed: \(error)") }
            problem = error
            show()
        } catch {
            note("the library could not be saved: \(ErrorKind.name(error))")
            fileProblem = "The library could not be saved on this iPhone. Look at the free space."
            show()
        }
    }

    /// The Mac sent it by itself, through iCloud. With edits on their way, the usual exchange is needed: it alone knows
    /// if a library has them. A question that waits for its answer is no reason: iCloud does not have this library any more
    /// when this returns, and the answer can be missing for a long time.
    func libraryCame(_ data: Data, madeAt: Date) async {
        guard let folder else { return }
        guard changes?.items.isEmpty == true else { return refresh() }
        let new: LibrarySnapshot
        do { new = try await Task.detached { try PhoneLink.decoder.decode(LibrarySnapshot.self, from: data) }.value } catch {
            note("a library that came by itself could not be read: \(ErrorKind.name(error))")
            return refresh()
        }
        // From here on without a wait: an edit or an answer can come in each one.
        guard changes?.items.isEmpty == true else { return refresh() }
        guard date.map({ madeAt > $0 }) ?? true, new.revision != snapshot?.revision else { return }
        do { try data.write(to: folder.appendingPathComponent(Self.libraryFile), options: .atomic) } catch {
            note("the library could not be saved: \(ErrorKind.name(error))")
            return refresh()
        }
        (snapshot, date, problem) = (new, madeAt, nil)
        UserDefaults.standard.set(date, forKey: Self.dateKey)
        note("library came by itself recordings=\(new.recordings.count)")
        show()
        find()
    }

    /// How many edits go alone in one round, after an error for all of them.
    static let mostAlone = 20

    /// First all edits that had no problem until now, in one request. When the Mac gives an error for it, each goes alone, so
    /// that one bad edit holds back no other. False when the Mac cannot be reached.
    private func sendEdits(_ client: MacClient, _ tried: inout Set<UUID>) async -> Bool {
        let next = (changes?.next() ?? []).filter { tried.insert($0.id).inserted }
        guard !next.isEmpty else { return true }
        let held = Set((changes?.items ?? []).filter(\.isHeldUp).map(\.id))
        let good = next.filter { !held.contains($0.id) }
        var alone = next.filter { held.contains($0.id) }
        do {
            if !good.isEmpty {
                do { try await send(good, client) } catch MacError.problem(let kind) where Self.isAboutTheEdits(kind) {
                    note("edits not taken: \(kind) count=\(good.count)")
                    alone = good + alone
                }
            }
            // Others can come after the first ones, when there are more than fit in one round.
            let turn = alone.count > Self.mostAlone ? alone.shuffled().prefix(Self.mostAlone) : alone[...]
            for change in turn {
                do { try await send([change], client) } catch MacError.problem(let kind) where Self.isAboutTheEdits(kind) {
                    note("one edit not taken: \(kind)")
                    try changes?.failed(change.id, lasting: ["http-400", "http-413", "http-422"].contains(kind))
                }
            }
            return true
        } catch let error as MacError {
            note("edits not sent: \(error)")
        } catch {
            note("the list of edits could not be written: \(ErrorKind.name(error))")
            fileProblem = "The list of edits could not be written. Look at the free space."
        }
        return false
    }

    /// The Mac answered, but with an error. A network error says nothing about the edits.
    private static func isAboutTheEdits(_ kind: String) -> Bool { kind.hasPrefix("http-") || kind == "answer-not-readable" }

    private func send(_ edits: [PhoneChange], _ client: MacClient) async throws {
        let answers = try await client.send(edits)
        try changes?.take(answers)
        note("edits sent=\(edits.count) " + Dictionary(grouping: answers, by: \.result.rawValue).map { "\($0.key)=\($0.value.count)" }.sorted().joined(separator: " "))
    }

    /// The app leaves the screen: edits that wait get some more seconds.
    func leave() {
        for id in drafts.keys { saveDraft(id) }
        guard changes?.next().isEmpty == false, link != nil else { return }
        let time = ExtraTime("Send the edits")
        refresh()
        Task {
            while isRefreshing { try? await Task.sleep(for: .milliseconds(200)) }
            time.end()
        }
    }

    // MARK: Edits

    /// Gives back what is wrong, or nil when the edit is on the disk.
    @discardableResult
    func edit(_ recording: LibraryRecording, _ edit: PhoneEdit) -> String? { self.edit(recording.id, title: recording.title, edit) }

    private func edit(_ id: UUID, title: String, _ edit: PhoneEdit) -> String? {
        do {
            guard changes != nil else { return fileProblem }
            try changes?.add(PhoneChange(recordingID: id, seenUpdatedAt: snapshot?.recordings.first { $0.id == id }?.updatedAt, edit: edit), title: title)
        } catch {
            note("an edit could not be saved: \(ErrorKind.name(error))")
            return "The change could not be saved on this iPhone. Look at the free space. Nothing was changed."
        }
        show()
        refresh()
        return nil
    }

    // MARK: Notes that are being typed

    struct Draft: Codable, Equatable {
        /// The title of the recording, when it is gone before the typing ends.
        var title: String
        /// The notes when the typing began.
        var before: String
        var text: String
    }
    /// On the disk after each change, because iOS can end the app at any time.
    @Published private(set) var drafts: [UUID: Draft] = [:]

    func type(_ text: String, in recording: LibraryRecording) {
        drafts[recording.id] = Draft(title: recording.title, before: drafts[recording.id]?.before ?? recording.notes, text: text)
        writeDrafts()
    }

    /// Makes an edit from what was typed. Also when the recording is gone: then the person sees the text (`notFound`).
    @discardableResult
    func saveDraft(_ id: UUID) -> String? {
        guard let draft = drafts[id] else { return nil }
        if draft.text != draft.before, let wrong = edit(id, title: draft.title, .notes(old: draft.before, new: draft.text)) { return wrong }
        drafts[id] = nil
        writeDrafts()
        return nil
    }

    private func writeDrafts() {
        guard let file = folder?.appendingPathComponent(Self.draftsFile) else { return }
        do { try PhoneLink.encoder.encode(drafts).write(to: file, options: .atomic) } catch {
            note("the typed notes could not be written: \(ErrorKind.name(error))")
            fileProblem = "The notes that you type cannot be saved on this iPhone. Look at the free space."
        }
    }

    /// What was typed when the app ended becomes an edit.
    private func openDrafts(_ file: URL) {
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        do {
            drafts = try PhoneLink.decoder.decode([UUID: Draft].self, from: Data(contentsOf: file))
            for id in drafts.keys { saveDraft(id) }
        } catch {
            note("the typed notes could not be read: \(ErrorKind.name(error))")
            try? FileManager.default.moveItem(at: file, to: file.appendingPathExtension("unreadable-\(Int(Date.now.timeIntervalSince1970))"))
            fileProblem = fileProblem ?? "The notes that you typed last cannot be read. The file is kept."
        }
    }

    func delete(_ recording: LibraryRecording) -> String? {
        guard let seen = snapshot?.recordings.first(where: { $0.id == recording.id }) else { return "This recording is not in the library any more." }
        let wrong = edit(recording, .delete(seenUpdatedAt: seen.updatedAt, seenEndedAt: seen.endedAt))
        if wrong == nil { deleted(seen) }
        return wrong
    }

    private func change(_ action: (inout ChangeQueue) throws -> Void) {
        guard var queue = changes else { return }
        do { try action(&queue) } catch {
            note("the list of edits could not be written: \(ErrorKind.name(error))")
            fileProblem = "The list of edits could not be written. Look at the free space."
            return
        }
        changes = queue
        show()
    }

    /// The person drops an edit that could not be made.
    func drop(_ item: ChangeQueue.Item) { change { try $0.remove(item.id) } }
    func close(_ message: ChangeQueue.Message) { change { try $0.close(message.id) } }

    /// The recording changed on the Mac after the person saw it, and they still want to delete it.
    func deleteAnyway(_ item: ChangeQueue.Item) {
        guard let seen = snapshot?.recordings.first(where: { $0.id == item.change.recordingID }) else { return drop(item) }
        change { try $0.replace(item.id, with: PhoneChange(recordingID: seen.id, seenUpdatedAt: seen.updatedAt, edit: .delete(seenUpdatedAt: seen.updatedAt, seenEndedAt: seen.endedAt)), title: seen.title) }
        deleted(seen)
        refresh()
    }

    /// The Mac still has it, so it can be deleted.
    func isOnTheMac(_ id: UUID) -> Bool { snapshot?.recordings.contains { $0.id == id } ?? false }

    var needThePerson: [ChangeQueue.Item] { changes?.items.filter(\.needsThePerson) ?? [] }
    var waitingChanges: Int { changes?.items.filter { $0.state == .waiting }.count ?? 0 }
    func isWaiting(_ id: UUID) -> Bool { changes?.items.contains { $0.state == .waiting && $0.change.recordingID == id } ?? false }
    /// An unsynced mark in either direction must never open a sharing window.
    func mayShare(_ id: UUID) -> Bool {
        guard let changes, fileProblem == nil else { return false }
        guard let saved = snapshot?.recordings.first(where: { $0.id == id }) else {
            // A glasses clip can be local-only. Keep pending marks in force even if the Mac dropped its row.
            return !isPrivateMarkWaiting(id)
        }
        return recording(id) != nil && !AssistantSources.isPrivate(saved, changes.items)
    }

    /// Until the Mac has it, other apps can still get the recording.
    func isPrivateMarkWaiting(_ id: UUID) -> Bool {
        changes?.items.contains { item in
            guard item.state == .waiting, item.change.recordingID == id, case .tags(let added, let removed) = item.change.edit else { return false }
            return (added + removed).contains(where: PrivateMark.isMark)
        } ?? false
    }

    // MARK: Recordings that the Mac does not know yet

    func lookAtPages(_ ledger: PendantPageLedger) {
        self.ledger = ledger
        find()
    }

    private func find() {
        guard let ledger else { return }
        // In the background nobody looks at the list.
        guard UIApplication.shared.applicationState != .background else { return }
        guard !isFinding else { mustFindAgain = true; return }
        isFinding = true
        Task {
            repeat {
                mustFindAgain = false
                let found = await finder.find(in: ledger, imported: snapshot?.importedPages ?? [:])
                if local != found { local = found.reversed() }
            } while mustFindAgain
            isFinding = false
            looked()
        }
    }
}
