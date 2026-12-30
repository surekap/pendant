#if canImport(AVFoundation)
import Combine
import Foundation
import SwiftUI

/// The files on the import screen, for both apps. They are read one after the other, and "Cancel" also ends the reading.
@MainActor
public final class ImportDrafts: ObservableObject {
    @Published public var all: [ImportDraft] = []
    @Published public private(set) var isReading = false
    @Published public private(set) var isImporting = false
    /// What is known about a file from before. An error leaves the file on the screen, with the message.
    public var before: (SoundFile) async throws -> ImportDraft.Before = { _ in .new }
    /// The app does not need this file any more.
    public var leave: (URL) -> Void = { _ in }

    private var next: [URL] = []
    private var current: URL?
    private var reading: Task<Void, Never>?

    public init() {}

    /// For the row of a file. A row can ask one more time after its file left the list, so it never goes by the place in the
    /// list: that ended the app.
    public func binding(_ draft: ImportDraft) -> Binding<ImportDraft> {
        Binding(get: { self.all.first { $0.id == draft.id } ?? draft },
                set: { new in if let place = self.all.firstIndex(where: { $0.id == draft.id }) { self.all[place] = new } })
    }

    public var ready: Int { all.count { $0.plan != nil } }

    /// Also while other files are read or imported. A file that is on the screen already changes nothing.
    public func open(_ urls: [URL]) {
        for url in urls {
            let known = (all.map(\.url) + next + [current].compactMap { $0 }).map(Self.path)
            if !known.contains(Self.path(url)) { next.append(url) }
        }
        guard reading == nil, !next.isEmpty else { return }
        isReading = true
        reading = Task {
            while !next.isEmpty {
                let url = next.removeFirst()
                current = url
                let draft = await look(url)
                if Task.isCancelled { return }
                current = nil
                if let hash = draft.file?.sha256, all.contains(where: { $0.file?.sha256 == hash }) { leave(url) } else { all.append(draft) }
            }
            (reading, isReading) = (nil, false)
        }
    }

    private static func path(_ url: URL) -> String { url.resolvingSymlinksInPath().standardizedFileURL.path }

    private func look(_ url: URL) async -> ImportDraft {
        var draft = await ImportDraft.look(at: url)
        guard let file = draft.file else { return draft }
        do { draft.before = try await before(file) } catch { draft.failure = "The library cannot be read now. Try again later." }
        return draft
    }

    /// "Cancel". Nothing that is read later comes back.
    public func cancel() {
        guard !isImporting else { return }
        reading?.cancel()
        let urls = all.map(\.url) + next + [current].compactMap { $0 }
        (reading, isReading, current, next, all) = (nil, false, nil, [], [])
        urls.forEach(leave)
    }

    public func remove(_ draft: ImportDraft) {
        all.removeAll { $0.id == draft.id }
        leave(draft.url)
    }

    /// What was imported goes from the list. What failed stays, with the reason, and the person can try again.
    public func importAll(_ take: (ImportDraft, ImportPlan) async throws -> Void) async {
        guard !isImporting else { return }
        isImporting = true
        for draft in all {
            guard let plan = draft.plan, let file = draft.file else { continue }
            do {
                try await take(draft, plan)
                remove(draft)
            } catch {
                let known = try? await before(file)
                guard let place = all.firstIndex(where: { $0.id == draft.id }) else { continue }
                all[place].failure = ImportDraft.text(error)
                if let known { all[place].before = known }
            }
        }
        for draft in all where draft.failure == nil && draft.problem == nil && draft.plan == nil && !draft.waitsForThePerson { remove(draft) }
        isImporting = false
    }
}
#endif
