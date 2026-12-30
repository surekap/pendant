import Domain
import PendantKit
import SwiftUI
import UIKit

/// Sound files from other apps ("Share", then Chinwaggle). iOS copies a file into the folder of this app. The person looks at it,
/// it becomes sound parts, and it goes to the Mac with all other sound (`source`, sent by `Uploader`). The copy here goes when
/// the Mac has everything and the library on this iPhone shows the recording.
@MainActor
final class FileImports: ObservableObject {
    struct Waiting: Identifiable, Equatable {
        let plan: ImportPlan
        var progress: RecordingOutbox.Progress?
        /// The file of this import is gone. The person must share it again.
        var isBroken = false
        /// All of it is on the iPhone, so it can go.
        var isReady = true
        var id: UUID { plan.id }
        var title: String { (plan.name as NSString).deletingPathExtension }

        /// All of it. A deletion there is not that.
        var isOnTheMac: Bool {
            guard isReady, !isBroken, let progress, progress.waiting == 0, progress.refused == 0 else { return false }
            return progress.place != RecordingState.Place.deleted && progress.place != RecordingState.Place.textOnly
        }

        /// Where it is, for the row in the list and for the import screen.
        func text(hasLink: Bool, macTakesSound: Bool?) -> String {
            if isBroken { return "The import was interrupted. Share the file again." }
            if !isReady { return "The import is not complete yet." }
            switch progress?.place {
            case RecordingState.Place.deleted?, RecordingState.Place.textOnly?: return "You deleted this recording on the Mac."
            case RecordingState.Place.notInLibrary?: return "Not in the library of the Mac"
            default: break
            }
            guard hasLink else { return "Only on this iPhone" }
            if macTakesSound == false { return "Only on this iPhone. Update Chinwaggle on your Mac." }
            // Nil: another Mac, perhaps, and what is confirmed is of the one before.
            guard macTakesSound != nil, let progress, progress.waiting == 0 else { return "Waits for the Mac" }
            return progress.refused > 0 ? "The Mac did not take all of it. Drop the file on the Mac instead." : "The Mac has the file. It makes the recording."
        }
    }

    let list = ImportDrafts()
    @Published private(set) var waiting: [Waiting] = []
    @Published var isShown = false
    var note: (String) -> Void = { _ in }
    var link: () -> PhoneLinkCode? = { nil }
    /// Something can go to the Mac now.
    var changed: () -> Void = {}
    /// For a row that is gone on the Mac without a deletion.
    var importAgain: (UUID) -> Void = { _ in }
    /// The recordings that the library on this iPhone shows.
    var shown: () -> Set<UUID> = { [] }

    private var shelf: ImportShelf?
    private var broken: Set<UUID> = []
    /// What a stop of the app interrupted. It starts when the person opens the app: at a start for Bluetooth, the time belongs
    /// to the Pendant.
    private var finishing: Task<Void, Never>?
    private let session: URLSession
    private let inboxes: [URL]

    /// Where iOS puts the copy of a shared file: the second one from Files on iOS 27, the first one in the older way.
    static let inboxes = [URL.documentsDirectory.appendingPathComponent("Inbox", isDirectory: true),
                          FileManager.default.temporaryDirectory.appendingPathComponent("\(Bundle.main.bundleIdentifier ?? "")-Inbox", isDirectory: true)]

    /// The person waits for this answer.
    private static let quick: URLSession = {
        let settings = URLSessionConfiguration.ephemeral
        settings.timeoutIntervalForRequest = 5
        settings.urlCache = nil
        return URLSession(configuration: settings)
    }()

    init(session: URLSession = FileImports.quick, inboxes: [URL] = FileImports.inboxes) {
        (self.session, self.inboxes) = (session, inboxes)
        list.leave = { [weak self] in self?.removeCopy($0) }
        list.before = { [weak self] in await self?.before($0) ?? .new }
    }

    /// After the first unlock.
    func open(folder: URL) {
        guard shelf == nil else { return }
        shelf = ImportShelf(folder: folder)
        Task { await look() }
    }

    /// The person opened the app. Files that iOS gave, and that nobody decided about, come back on the screen.
    func appOpened() {
        guard let shelf else { return }
        if finishing == nil {
            finishing = Task {
                let time = ExtraTime("Complete an import")
                broken = Set(await Task.detached(priority: .utility) { shelf.finish() }.value.map(\.id))
                time.end()
                await look()
                changed()
            }
        }
        let left = inboxes.flatMap { (try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil)) ?? [] }.filter { !$0.lastPathComponent.hasPrefix(".") }
        if !left.isEmpty {
            list.open(left)
            isShown = true
        }
    }

    /// iOS gave a file to the app. It can come before the first unlock: reading needs no store.
    func take(_ url: URL) {
        guard url.isFileURL else { return }
        list.open([url])
        isShown = true
    }

    /// The Mac can say it. Without an answer the file counts as new, and the Mac sorts it out later.
    private func before(_ file: SoundFile) async -> ImportDraft.Before {
        let id = ImportPlan.id(of: file.sha256)
        if let shelf, shelf.isReady(id) { return .here }
        guard let link = link(), let states = try? await MacClient(link, session: session).recordingStates() else { return .new }
        return ImportDraft.before(states.first { $0.id == id }, of: file.sha256)
    }

    /// Only the copy that iOS made for this app.
    private func removeCopy(_ url: URL) {
        guard inboxes.contains(where: { url.resolvingSymlinksInPath().deletingLastPathComponent().path == $0.resolvingSymlinksInPath().path }) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    func importAll() async {
        guard let shelf else { return }
        await finishing?.value
        let time = ExtraTime("Import a sound file")
        await list.importAll { draft, plan in
            do { try await Task.detached(priority: .userInitiated) { try shelf.add(draft.url, plan: plan) }.value } catch {
                note("a sound file could not be imported: \(ErrorKind.name(error))")
                throw error
            }
            broken.remove(plan.id)
            note("a sound file was imported seconds=\(Int(plan.seconds))") // never its name
        }
        time.end()
        await look()
        changed()
    }

    /// The person does not want it any more. What the Mac has stays there.
    func removeWaiting(_ id: UUID) async {
        guard let shelf else { return }
        await finishing?.value // it would write parts again
        try? shelf.remove(id)
        await shelf.outbox.forget(id)
        broken.remove(id)
        await look()
    }

    func look() async {
        guard let shelf else { return }
        var all: [Waiting] = []
        for plan in shelf.plans() { all.append(Waiting(plan: plan, progress: try? await shelf.outbox.progress(of: plan.id), isBroken: broken.contains(plan.id), isReady: shelf.isReady(plan.id))) }
        if all != waiting { waiting = all }
    }

    /// Files whose row in the list is the one of the Mac, and that are not completely there.
    func behind(_ shown: Set<UUID>) -> [Waiting] { waiting.filter { shown.contains($0.id) && !$0.isOnTheMac } }

    // MARK: - To the Mac

    /// For `SoundLink.sources`. Nil before the first unlock.
    var source: SoundSource? {
        shelf.map { shelf in SoundSource(outbox: shelf.outbox, notReady: { await Task.detached { shelf.notReady() }.value }) }
    }

    /// `SoundLink` has given them to the outbox already.
    func statesCame(_ states: [RecordingState]) async {
        guard let shelf else { return }
        do {
            let shown = shown()
            var gone = try await shelf.removeCopies(states, shown: shown)
            // The person deleted the recording there, or its sound. A copy that never went out stays: they can have imported the
            // file again without contact to the Mac, and must see what happened.
            for plan in shelf.plans() where states.contains(where: { $0.id == plan.id && [RecordingState.Place.deleted, RecordingState.Place.textOnly].contains($0.place) }) {
                guard await shelf.outbox.wentOut(plan.id) else { continue }
                try shelf.remove(plan.id)
                gone.append(plan.id)
            }
            for id in gone { await shelf.outbox.forget(id) }
            if !gone.isEmpty { note("imported files: copies removed, the Mac has them=\(gone.count)") }
        } catch { note("the copy of an imported file could not be removed: \(ErrorKind.name(error))") }
        await look()
    }
}
