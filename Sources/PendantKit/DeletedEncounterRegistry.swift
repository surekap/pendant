import Foundation

/// One page of a recording that the user deleted, and its time in the order of the pages (`effectiveTimestamps`).
/// The time stays known after the page is gone, so that speech before and after it is never joined across it.
public struct DeletedPage: Hashable, Sendable {
    public let identity: PendantPageIdentity
    public let time: UInt64?
    /// The hash of the raw page. Nil for a page that was noted before the list kept it.
    public let rawPageHash: String?

    public init(identity: PendantPageIdentity, time: UInt64?, rawPageHash: String? = nil) {
        self.identity = identity
        self.time = time
        self.rawPageHash = rawPageHash
    }
}

/// Remembers every page of the recordings that the user deleted. The import leaves out exactly these pages, also when
/// the pendant sends them again, and only these pages may be removed from the vault. A page with the same number but
/// another hash is new audio, not the deleted page.
///
/// The old file is a plain list with one page key for each deleted encounter. Such a key counts as one single page.
/// Unreadable history stays in place. Imports and mutations must wait for recovery.
public struct DeletedEncounterRegistry: Equatable, Sendable {
    private struct Stored: Codable {
        /// The pages of one burst, each as [sequence, page index, time in milliseconds or -1].
        struct Burst: Codable {
            var device: String
            var session: String
            var run: String
            var pages: [[Int64]]
            /// The hash of each raw page in `pages`, "" when it is not known. Older files do not have this list.
            var hashes: [String]?
        }
        var version = 2
        /// Keys from the old format, whose pages are not known by identity.
        var keys: [String]
        var bursts: [Burst]
    }

    /// In the library folder.
    public static let fileName = "deleted-pendant-encounters.json"

    private var file: HistoryFile
    /// Keys of the old format.
    public private(set) var oldKeys: Set<String> = []
    /// More than one for a number that was used again, and deleted again. Ordered by hash.
    private var noted: [PendantPageIdentity: [DeletedPage]] = [:]
    public var damagedFile: URL? { file.damagedFile }
    public var historyProblem: HistoryProblem? { file.problem }
    public func validateHistory() throws { try file.validate() }

    public init(fileURL: URL) {
        var old: Set<String> = []
        var known: [PendantPageIdentity: [DeletedPage]] = [:]
        file = HistoryFile(fileURL) { data in (old, known) = try Self.read(data) }
        oldKeys = old
        noted = known
    }

    /// The Pendant IDs of the deleted pages. A list in the oldest format does not tell them.
    static func deviceIDs(in data: Data) throws -> Set<String> { Set(try read(data).pages.keys.map(\.deviceID)) }

    private static func read(_ data: Data) throws -> (oldKeys: Set<String>, pages: [PendantPageIdentity: [DeletedPage]]) {
        if let keys = try? JSONDecoder().decode([String].self, from: data) { return (Set(keys), [:]) }
        let stored = try JSONDecoder().decode(Stored.self, from: data)
        guard stored.version == 2 else { throw HistoryProblem.unsupportedVersion }
        var pages: [PendantPageIdentity: [DeletedPage]] = [:]
        for burst in stored.bursts {
            for (index, page) in burst.pages.enumerated() {
                guard page.count == 3, burst.hashes.map({ $0.count == burst.pages.count }) ?? true else { throw CocoaError(.fileReadCorruptFile) }
                let identity = PendantPageIdentity(deviceID: burst.device, sessionID: burst.session, runID: burst.run,
                                                   sequence: Int(page[0]), pageIndex: Int(page[1]))
                let hash = burst.hashes.flatMap { $0[index].isEmpty ? nil : $0[index] }
                pages[identity, default: []].append(DeletedPage(identity: identity, time: page[2] < 0 ? nil : UInt64(page[2]), rawPageHash: hash))
            }
        }
        return (Set(stored.keys), pages)
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.noted == rhs.noted && lhs.oldKeys == rhs.oldKeys }

    public var isEmpty: Bool { noted.isEmpty && oldKeys.isEmpty }
    public var pages: [DeletedPage] { noted.values.flatMap { $0 } }
    /// The key of every deleted page.
    public var keys: Set<String> { oldKeys.union(noted.keys.map(\.stableKey)) }

    /// True when the user deleted this page. An entry without a hash stands for every page with its number.
    /// `key` is the page's stable key, if the caller has it already.
    public func contains(_ identity: PendantPageIdentity, rawPageHash: String, key: String? = nil) -> Bool {
        noted[identity]?.contains { $0.rawPageHash == nil || $0.rawPageHash == rawPageHash } ?? false
            || (!oldKeys.isEmpty && oldKeys.contains(key ?? identity.stableKey))
    }

    /// True when a page with this number was deleted, whatever it held.
    func notes(_ identity: PendantPageIdentity, key: String) -> Bool {
        noted[identity] != nil || (!oldKeys.isEmpty && oldKeys.contains(key ?? identity.stableKey))
    }

    /// Adds pages and returns the ones that were not there yet, for `remove` if the delete fails. When the file cannot
    /// be saved it throws, and nothing is added.
    @discardableResult
    public mutating func insert(_ pages: [DeletedPage]) throws -> [DeletedPage] {
        try validateHistory()
        let added = pages.filter { page in
            !(noted[page.identity]?.contains { $0.rawPageHash == nil || page.rawPageHash == nil || $0.rawPageHash == page.rawPageHash } ?? false)
        }
        guard !added.isEmpty else { return [] }
        var updated = noted
        for page in added { updated[page.identity] = ((updated[page.identity] ?? []) + [page]).sorted { $0.rawPageHash ?? "" < $1.rawPageHash ?? "" } }
        try save(updated)
        return added
    }

    /// Takes pages out again, because the recording they belong to was not deleted after all.
    public mutating func remove(_ pages: [DeletedPage]) throws {
        guard !pages.isEmpty else { return }
        var updated = noted
        for page in pages {
            let left = updated[page.identity]?.filter { $0.rawPageHash != page.rawPageHash } ?? []
            updated[page.identity] = left.isEmpty ? nil : left
        }
        try save(updated)
    }

    private mutating func save(_ updated: [PendantPageIdentity: [DeletedPage]]) throws {
        struct Burst: Hashable, Comparable {
            let device, session, run: String
            static func < (l: Burst, r: Burst) -> Bool { (l.device, l.session, l.run) < (r.device, r.session, r.run) }
        }
        let grouped = Dictionary(grouping: updated.values.joined()) { Burst(device: $0.identity.deviceID, session: $0.identity.sessionID, run: $0.identity.runID) }
        let bursts = grouped.keys.sorted().map { burst in
            let pages = grouped[burst]!.sorted {
                ($0.identity.sequence, $0.identity.pageIndex, $0.rawPageHash ?? "") < ($1.identity.sequence, $1.identity.pageIndex, $1.rawPageHash ?? "")
            }
            return Stored.Burst(device: burst.device, session: burst.session, run: burst.run, pages: pages.map {
                [Int64($0.identity.sequence), Int64($0.identity.pageIndex), $0.time.flatMap(Int64.init(exactly:)) ?? -1]
            }, hashes: pages.map { $0.rawPageHash ?? "" })
        }
        try file.write(JSONEncoder().encode(Stored(keys: oldKeys.sorted(), bursts: bursts)))
        noted = updated
    }
}

public enum HistoryProblem: Error, Sendable {
    case unreadable, corrupt, unsupportedVersion, missingPrimary, changed
}

/// Deletions and cuts cannot be reconstructed from the raw pages. Never rename an unreadable
/// history away or treat a missing primary with a recovery copy as a fresh library.
struct HistoryFile: Sendable {
    let url: URL
    private(set) var problem: HistoryProblem?
    var damagedFile: URL? { problem == nil ? nil : url }
    private var snapshot: Data?
    private var backup: URL { url.appendingPathExtension("backup") }

    init(_ url: URL, read: (Data) throws -> Void) {
        self.url = url
        do {
            snapshot = try current()
            if let snapshot { try read(snapshot) }
        } catch let issue as HistoryProblem { problem = issue }
        catch { problem = snapshot == nil ? .unreadable : .corrupt }
    }

    private func current() throws -> Data? {
        do { return try Data(contentsOf: url) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            let folder = url.deletingLastPathComponent()
            let files: [String]
            do { files = try FileManager.default.contentsOfDirectory(atPath: folder.path) }
            catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
            let prefix = url.deletingPathExtension().lastPathComponent + ".damaged-"
            guard !files.contains(url.lastPathComponent), !files.contains(backup.lastPathComponent),
                  !files.contains(where: { $0.hasPrefix(prefix) }) else {
                throw HistoryProblem.missingPrimary
            }
            return nil
        }
    }

    func validate() throws {
        if let problem { throw problem }
        guard try current() == snapshot else { throw HistoryProblem.changed }
    }

    mutating func write(_ data: Data) throws {
        try validate()
        // Keep the last committed version for manual recovery. Never silently roll back a deletion.
        if let snapshot { try snapshot.write(to: backup, options: .atomic) }
        try data.write(to: url, options: .atomic)
        snapshot = data
        try? data.write(to: backup, options: .atomic)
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
