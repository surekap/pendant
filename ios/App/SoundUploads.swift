import Domain
import Foundation
import PendantKit

extension Storage {
    /// The bundle of sound that is with iOS. It is a copy.
    static let soundBundles = notes.appendingPathComponent("sound-bundles", isDirectory: true)
}

/// One store of sound that goes to the inbox of the Mac, such as that of the glasses.
struct SoundSource {
    let outbox: RecordingOutbox
    /// The recording that runs now. It goes after its end: before that, each new part would be an upload of its own.
    var running: @MainActor () -> UUID? = { nil }
    /// Others that must not go now, such as an import that is not complete.
    var notReady: @Sendable () async -> Set<UUID> = { [] }
}

/// What `Uploader` needs to send sound. It is apart from the pages: one bundle at a time, with a pause of its own, so that no
/// problem here stops a page of the Pendant. Each device has a source; the name of the source is in the name of the upload.
@MainActor
final class SoundUploads {
    /// The names have no space, and do not change: iOS can give the answer to a later version of the app. The first one by
    /// name goes first: "assistant", which is only text, "glasses", which are small and only here, and then "imports", which can be very large.
    var sources: [String: SoundSource] = [:] { didSet { lookAgain() } }
    /// The Mac has an inbox.
    var isAllowed: () -> Bool = { false }
    /// The Mac answered 404.
    var macHasNoInbox: () -> Void = {}
    /// An answer was applied.
    var answered: () -> Void = {}

    /// The name of the upload that is with iOS.
    private(set) var open: String?
    private var isFromBackground = false, madeAt = Date.distantPast
    private(set) var pause = RetryPause()
    private var wasNetwork = false
    /// iOS may suspend the app soon.
    var isLeaving = false
    /// False after a look that found nothing, until something changed. The next look reads the disk.
    private(set) var mayHaveMore = true
    private var looks = 0
    /// The Mac took nothing of these the last time. The others go first.
    private var last: Set<UUID> = []
    private(set) var work: Task<Void, Never>?
    private var works = 0
    private let folder: URL

    init(folder: URL = Storage.soundBundles) { self.folder = folder }

    /// `byNetwork`: there was no answer. When the Mac answers again, that is over. An answer that was an error is not: the same
    /// bundle would go each minute.
    func failed(byNetwork: Bool = false) {
        pause.failed(at: .now)
        wasNetwork = byNetwork
    }
    func macAnswered() { if wasNetwork { resetPause() } }
    func resetPause() { pause.reset() }

    func lookAgain() { (mayHaveMore, looks) = (true, looks + 1) }

    // MARK: The names: "sounds <source> <UUID>"

    private nonisolated static let prefix = "sounds "
    nonisolated static func isMine(_ name: String) -> Bool { name.hasPrefix(prefix) }
    private static func parts(_ name: String) -> (source: String, id: String)? {
        let parts = name.split(separator: " ")
        return parts.count == 3 ? (String(parts[1]), String(parts[2])) : nil
    }
    func file(_ name: String) -> URL? { Self.parts(name).map { folder.appendingPathComponent($0.id) } }

    // MARK: One bundle

    struct Next { let name: String, bundle: RecordingOutbox.Bundle }

    /// Writes the file for iOS. Nil when nothing waits.
    func next() async throws -> Next? {
        let look = looks
        if let next = try await next(without: last) { return next }
        if !last.isEmpty {
            last = []
            if let next = try await next(without: []) { return next }
        }
        if look == looks { mayHaveMore = false }
        return nil
    }

    private func next(without others: Set<UUID>) async throws -> Next? {
        for (source, one) in sources.sorted(by: { $0.key < $1.key }) {
            guard let bundle = try await one.outbox.next(skipping: others.union(await one.notReady()).union([one.running()].compactMap { $0 })) else { continue }
            let id = UUID().uuidString
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try bundle.data.write(to: folder.appendingPathComponent(id), options: .atomic)
            return Next(name: "\(Self.prefix)\(source) \(id)", bundle: bundle)
        }
        return nil
    }

    func handedOver(_ name: String, inBackground: Bool) { (open, isFromBackground, madeAt) = (name, inBackground, .now) }
    /// An upload of the run before. Nobody knows when it was made.
    func found(_ name: String) { (open, isFromBackground, madeAt) = (name, true, .distantPast) }
    /// iOS can hold an upload that was made in the background for a long time.
    var isHeld: Bool { open != nil && isFromBackground && abs(madeAt.timeIntervalSinceNow) > UploadGroups.longest }

    func ended(_ name: String) {
        if open == name { open = nil }
        remove(name)
    }
    func remove(_ name: String) { if let file = file(name) { try? FileManager.default.removeItem(at: file) } }

    /// Removes what an app that was ended left behind.
    func removeOthers() {
        let kept = open.flatMap(file)?.lastPathComponent
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where name != kept { try? FileManager.default.removeItem(at: folder.appendingPathComponent(name)) }
    }

    /// How many items need not go again.
    func apply(_ answer: PagesAnswer, to name: String) async throws -> Int {
        guard let source = Self.parts(name).flatMap({ sources[$0.source] }) else { return 0 }
        let settled = try await source.outbox.apply(answer)
        if settled == 0 { last.formUnion(answer.pages.compactMap { InboxName($0.name)?.recording }) }
        return settled
    }

    // MARK: One thing after the other

    /// `then` runs when nothing else is waiting here.
    func run(_ job: @escaping @MainActor () async -> Void, then: @escaping @MainActor () -> Void = {}) {
        let before = work
        works += 1
        work = Task { [turn = works] in
            await before?.value
            await job()
            guard turn == works else { return }
            work = nil
            then()
        }
    }

    /// Before iOS suspends the app: the next bundle is with iOS, or there is none.
    func settled() async {
        while let work { await work.value }
        isLeaving = false
    }
}
