import Foundation

/// One page of a recording that the user deleted, and its time in the order of the pages (`effectiveTimestamps`).
/// The time stays known after the page is gone, so that speech before and after it is never joined across it.
public struct DeletedPage: Hashable, Sendable {
    public let identity: PendantPageIdentity
    public let time: UInt64?

    public init(identity: PendantPageIdentity, time: UInt64?) {
        self.identity = identity
        self.time = time
    }
}

/// Remembers every page of the recordings that the user deleted. The import leaves out exactly these pages, also when
/// the pendant sends them again, and only these pages may be removed from the vault.
///
/// The old file is a plain list with one page key for each deleted encounter. Such a key counts as one single page.
/// A file that cannot be read is never overwritten: it is kept under another name (`damagedFile`), and the list starts empty.
public struct DeletedEncounterRegistry: Equatable, Sendable {
    private struct Stored: Codable {
        /// The pages of one burst, each as [sequence, page index, time in milliseconds or -1].
        struct Burst: Codable {
            var device: String
            var session: String
            var run: String
            var pages: [[Int64]]
        }
        var version = 2
        /// Keys from the old format, whose pages are not known by identity.
        var keys: [String]
        var bursts: [Burst]
    }

    private let file: GuardedFile
    /// Keys of the old format.
    public private(set) var oldKeys: Set<String> = []
    private var times: [PendantPageIdentity: UInt64?] = [:]
    public var damagedFile: URL? { file.damagedCopy }

    public init(fileURL: URL) {
        var old: Set<String> = []
        var known: [PendantPageIdentity: UInt64?] = [:]
        file = GuardedFile(fileURL) { data in
            if let keys = try? JSONDecoder().decode([String].self, from: data) { old = Set(keys); return }
            let stored = try JSONDecoder().decode(Stored.self, from: data)
            var pages: [PendantPageIdentity: UInt64?] = [:]
            for burst in stored.bursts {
                for page in burst.pages {
                    guard stored.version == 2, page.count == 3 else { throw CocoaError(.fileReadCorruptFile) }
                    let identity = PendantPageIdentity(deviceID: burst.device, sessionID: burst.session, runID: burst.run,
                                                       sequence: Int(page[0]), pageIndex: Int(page[1]))
                    pages[identity] = .some(page[2] < 0 ? nil : UInt64(page[2]))
                }
            }
            old = Set(stored.keys)
            known = pages
        }
        oldKeys = old
        times = known
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.times == rhs.times && lhs.oldKeys == rhs.oldKeys }

    public var isEmpty: Bool { times.isEmpty && oldKeys.isEmpty }
    public var pages: [DeletedPage] { times.map { DeletedPage(identity: $0.key, time: $0.value) } }
    /// The key of every deleted page.
    public var keys: Set<String> { oldKeys.union(times.keys.map(\.stableKey)) }

    /// `key` is the page's stable key, if the caller has it already.
    public func contains(_ identity: PendantPageIdentity, key: String? = nil) -> Bool {
        times[identity] != nil || (!oldKeys.isEmpty && oldKeys.contains(key ?? identity.stableKey))
    }

    /// Adds pages and returns the ones that were not there yet, for `remove` if the delete fails. When the file cannot
    /// be saved it throws, and nothing is added.
    @discardableResult
    public mutating func insert(_ pages: [DeletedPage]) throws -> [DeletedPage] {
        let added = pages.filter { times[$0.identity] == nil }
        guard !added.isEmpty else { return [] }
        var updated = times
        for page in added { updated[page.identity] = .some(page.time) }
        try save(updated)
        return added
    }

    /// Takes pages out again, because the recording they belong to was not deleted after all.
    public mutating func remove(_ pages: [DeletedPage]) throws {
        guard !pages.isEmpty else { return }
        var updated = times
        for page in pages { updated.removeValue(forKey: page.identity) }
        try save(updated)
    }

    private mutating func save(_ updated: [PendantPageIdentity: UInt64?]) throws {
        struct Burst: Hashable, Comparable {
            let device, session, run: String
            static func < (l: Burst, r: Burst) -> Bool { (l.device, l.session, l.run) < (r.device, r.session, r.run) }
        }
        let grouped = Dictionary(grouping: updated) { Burst(device: $0.key.deviceID, session: $0.key.sessionID, run: $0.key.runID) }
        let bursts = grouped.keys.sorted().map { burst in
            Stored.Burst(device: burst.device, session: burst.session, run: burst.run, pages: grouped[burst]!.map { page in
                [Int64(page.key.sequence), Int64(page.key.pageIndex), page.value.flatMap(Int64.init(exactly:)) ?? -1]
            }.sorted { ($0[0], $0[1]) < ($1[0], $1[1]) })
        }
        try file.write(JSONEncoder().encode(Stored(keys: oldKeys.sorted(), bursts: bursts)))
        times = updated
    }
}

/// A small file that must never be overwritten when it cannot be read. A damaged file is moved to another name. If that
/// does not work either, the file stays where it is and every write throws.
struct GuardedFile: Sendable {
    let url: URL
    /// Where the damaged file is now (the file itself when it could not be moved). Nil when nothing was wrong.
    let damagedCopy: URL?
    private let isLocked: Bool

    init(_ url: URL, now: Date = Date(), read: (Data) throws -> Void) {
        self.url = url
        guard FileManager.default.fileExists(atPath: url.path) else { damagedCopy = nil; isLocked = false; return }
        do {
            try read(Data(contentsOf: url))
            damagedCopy = nil
            isLocked = false
        } catch {
            let stamp = Int(now.timeIntervalSince1970 * 1_000)
            let copy = url.deletingLastPathComponent()
                .appendingPathComponent("\(url.deletingPathExtension().lastPathComponent).damaged-\(stamp).\(url.pathExtension)")
            do {
                try FileManager.default.moveItem(at: url, to: copy)
                damagedCopy = copy
                isLocked = false
            } catch {
                damagedCopy = url
                isLocked = true
            }
        }
    }

    func write(_ data: Data) throws {
        guard !isLocked else { throw CocoaError(.fileWriteNoPermission) }
        try data.write(to: url, options: .atomic)
    }
}
