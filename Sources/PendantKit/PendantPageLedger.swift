import Crypto
import Domain
import Foundation

/// A stable identifier for one raw page received from a pendant.
public struct PendantPageIdentity: Codable, Hashable, Sendable {
    public let deviceID: String
    public let sessionID: String
    public let runID: String
    public let sequence: Int
    public let pageIndex: Int

    public init(deviceID: String, sessionID: String, runID: String, sequence: Int, pageIndex: Int) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.runID = runID
        self.sequence = sequence
        self.pageIndex = pageIndex
    }
}

public extension PendantPageIdentity {
    /// A short stable name for this page. A recording is recognised across syncs by any of its
    /// page keys, and conversation cuts are stored as the key of the page where a new one starts.
    var stableKey: String {
        let source = "\(deviceID)\u{1F}\(sessionID)\u{1F}\(runID)\u{1F}\(sequence)\u{1F}\(pageIndex)"
        // Every page is named at every sync, so the digits are not made with `String(format:)`, which is slow.
        let digits = Array("0123456789abcdef".utf8)
        let hash = SHA256.hash(data: Data(source.utf8)).prefix(12).flatMap { [digits[Int($0 >> 4)], digits[Int($0 & 15)]] }
        return "encounter-" + String(decoding: hash, as: UTF8.self)
    }
}

public enum PendantPageState: String, Codable, Hashable, Sendable {
    case received
    case verified
    case failed
}

public struct PendantPageRecord: Codable, Hashable, Sendable {
    public let identity: PendantPageIdentity
    public let rawPageHash: String
    public let receivedAt: Date
    public var state: PendantPageState
    public var verification: SyncVerification

    public var permitsDeviceCleanup: Bool {
        state == .verified && verification.permitsDeviceCleanup
    }
}

public enum PendantPageIngestResult: Equatable, Sendable {
    case stored(PendantPageRecord)
    case duplicate(PendantPageRecord)
}

public enum PendantPageLedgerError: Error, Equatable, Sendable {
    case unsafeIdentifier(String)
    case invalidSequence
    case invalidPageIndex
    case payloadCollision(identity: PendantPageIdentity, existingHash: String, incomingHash: String)
    case rawPageHashMismatch(expected: String, supplied: String)
    case missingPage(PendantPageIdentity)
    case invalidLedger
}

/// A page came with the name of another page, and it could not be kept beside it.
public struct PendantConflictNotKept: Error {
    public let identity: PendantPageIdentity
    public let writeError: any Error
}

/// A dependency-free, append-only vault for raw pendant pages. It has no ACK API, and the only way
/// to delete is `remove`, which exists for the user's explicit "delete audio" / "delete recording".
///
/// The list of pages is a snapshot (`pendant-page-ledger.json`) plus a journal of what happened since
/// (`pendant-page-ledger.journal`, one record per line), so storing a page costs one line, not a rewrite of the
/// whole list. The journal is folded into the snapshot when it grows long or a page is removed. `flush()` makes the
/// pages and the list durable: call it before the pendant is told to free pages. Raw page files that no record names (a crash
/// between writing a file and its record) are given a record again when the ledger opens.
public final class PendantPageLedger: @unchecked Sendable {
    private struct Document: Codable {
        let version: Int
        var records: [PendantPageRecord]
    }

    private let rootURL: URL
    private let rawPagesURL: URL
    private let ledgerURL: URL
    private let journalURL: URL
    private let journalCompactionThreshold: Int
    private let disk: DiskFlush
    private let lock = NSLock()
    /// Pages that arrived since this ledger opened (also ones that were here before), and are not known to be on the
    /// disk itself. A page can be freed only after it arrived, so `flush` needs no others.
    private var unflushed: Set<PendantPageIdentity> = []
    private var flushed: Set<PendantPageIdentity> = []
    /// Files that were replaced since the running `flush` began: it may have handed over the old file.
    private var rewritten: Set<PendantPageIdentity> = []
    private var recordsByIdentity: [PendantPageIdentity: PendantPageRecord] { didSet { knownDeviceIDs = nil } }
    private var knownDeviceIDs: Set<String>?
    /// How often `deviceIDs` went through all records. For the tests.
    private(set) var deviceIDScans = 0
    private var journalLines = 0
    /// The journal ends in a line that a crash or a full disk cut off. The next line must not be joined to it.
    private var journalEndsInsideALine = false
    private var changes = 0

    public convenience init(rootURL: URL) throws {
        try self.init(rootURL: rootURL, journalCompactionThreshold: 5_000)
    }

    init(rootURL: URL, journalCompactionThreshold: Int, disk: DiskFlush = .disk) throws {
        self.disk = disk
        self.rootURL = rootURL.standardizedFileURL
        self.rawPagesURL = self.rootURL.appendingPathComponent("raw-pages", isDirectory: true)
        self.ledgerURL = self.rootURL.appendingPathComponent("pendant-page-ledger.json")
        self.journalURL = self.rootURL.appendingPathComponent("pendant-page-ledger.journal")
        self.journalCompactionThreshold = journalCompactionThreshold
        try FileManager.default.createDirectory(at: self.rawPagesURL, withIntermediateDirectories: true)

        var loaded: [PendantPageIdentity: PendantPageRecord] = [:]
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if FileManager.default.fileExists(atPath: ledgerURL.path) {
            do {
                let document = try decoder.decode(Document.self, from: Data(contentsOf: ledgerURL))
                guard document.version == 1 else { throw PendantPageLedgerError.invalidLedger }
                for record in document.records {
                    try Self.validate(record.identity)
                    guard loaded[record.identity] == nil else { throw PendantPageLedgerError.invalidLedger }
                    loaded[record.identity] = record
                }
            } catch let error as PendantPageLedgerError {
                throw error
            } catch {
                throw PendantPageLedgerError.invalidLedger
            }
        }
        // What happened since the snapshot. A line cut short by a crash, or naming a page whose file is gone (it was
        // removed after the journal was written), is skipped.
        var lines = 0
        if FileManager.default.fileExists(atPath: journalURL.path) {
            // A journal that cannot be read now is an error. It is never an empty one.
            let journal = try Data(contentsOf: journalURL)
            journalEndsInsideALine = journal.last.map { $0 != UInt8(ascii: "\n") } ?? false
            for line in journal.split(separator: UInt8(ascii: "\n")) {
                guard let record = try? decoder.decode(PendantPageRecord.self, from: Data(line)), (try? Self.validate(record.identity)) != nil,
                      FileManager.default.fileExists(atPath: Self.rawURL(for: record.identity, in: rawPagesURL).path) else { continue }
                loaded[record.identity] = record
                lines += 1
            }
        }
        self.recordsByIdentity = loaded
        self.journalLines = lines
        recoverOrphanedRawPages()
    }

    public convenience init(root: URL) throws {
        try self.init(rootURL: root)
    }

    private static let sharedLock = NSLock()
    private static var sharedLedgers: [URL: PendantPageLedger] = [:]

    /// The one ledger of a vault folder, for everything in the app to use. Each ledger saves its own in-memory
    /// copy, so two of them on one folder overwrite each other: a page the pendant client had just stored could vanish
    /// when a deletion saved an older copy, and a deleted page could come back. Tests may still build their own.
    public static func shared(rootURL: URL) throws -> PendantPageLedger {
        let key = URL(fileURLWithPath: rootURL.standardizedFileURL.path, isDirectory: true)
        sharedLock.lock(); defer { sharedLock.unlock() }
        if let existing = sharedLedgers[key] { return existing }
        let ledger = try PendantPageLedger(rootURL: key)
        sharedLedgers[key] = ledger
        return ledger
    }

    /// Pages whose name already belonged to a page with other bytes. They are kept for a person to look at, and nothing
    /// may be freed on the pendant while one is here.
    public var conflictingPagesFolder: URL { rootURL.appendingPathComponent("conflicting-pages", isDirectory: true) }

    /// Where a person puts a page from `conflictingPagesFolder` after looking at it. It stays here: it can be the only copy.
    /// While it is here and whole, the same page is not a clash when the pendant sends it again.
    var releasedPagesFolder: URL { rootURL.appendingPathComponent("released-pages", isDirectory: true) }

    /// A person accepts that the waiting pages share their numbers with other pages. Moves them to `releasedPagesFolder`
    /// and returns how many. Moving the files there by hand does the same.
    func releaseConflictingPages() throws -> Int {
        lock.lock(); defer { lock.unlock() }
        guard try hasConflictingPages() else { return 0 }
        try FileManager.default.createDirectory(at: releasedPagesFolder, withIntermediateDirectories: true)
        let waiting = try FileManager.default.contentsOfDirectory(at: conflictingPagesFolder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "raw" }
        for file in waiting {
            // The copy is on the disk itself before the waiting one goes.
            let released = releasedPagesFolder.appendingPathComponent(file.lastPathComponent)
            try Data(contentsOf: file).write(to: released, options: .atomic)
            try disk.handOver(released)
            try disk.handOver(rootURL)
            try disk.writeOut(releasedPagesFolder)
            try FileManager.default.removeItem(at: file)
        }
        return waiting.count
    }

    private func clashFileName(_ identity: PendantPageIdentity, hash: String) -> String { "\(identity.stableKey)-\(hash.prefix(12)).raw" }

    private func isReleased(_ payload: Data, identity: PendantPageIdentity, hash: String) -> Bool {
        (try? Data(contentsOf: releasedPagesFolder.appendingPathComponent(clashFileName(identity, hash: hash)))) == payload
    }

    /// The released page has a good file that is on the disk itself, also when a person moved it there by hand.
    func hasReleasedFile(_ identity: PendantPageIdentity, hash: String) -> Bool {
        let url = releasedPagesFolder.appendingPathComponent(clashFileName(identity, hash: hash))
        guard (try? disk.writeOut(url)) != nil, (try? disk.writeOut(releasedPagesFolder)) != nil,
              let bytes = try? Data(contentsOf: url, options: .uncached) else { return false }
        return Self.sha256Hex(bytes) == hash
    }

    /// One line for each page in `conflictingPagesFolder`, also after it was moved out.
    static let conflictLogName = "conflicting-pages.log"

    /// Throws when the folder is there and cannot be read: then nobody knows.
    func hasConflictingPages() throws -> Bool {
        do {
            return try FileManager.default.contentsOfDirectory(at: conflictingPagesFolder, includingPropertiesForKeys: nil)
                .contains { $0.pathExtension == "raw" }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return false
        }
    }

    /// The vault folder this ledger lives in.
    public var rootDirectory: URL { rootURL }

    public var records: [PendantPageRecord] {
        // Sorted after the lock, so that a page that arrives meanwhile does not wait.
        let all = lock.withLock { recordsByIdentity }
        return all.values.sorted { $0.receivedAt < $1.receivedAt }
    }

    /// The number of pages, without building the sorted list.
    public var recordCount: Int {
        lock.lock(); defer { lock.unlock() }
        return recordsByIdentity.count
    }

    /// The Pendant IDs in the names of the stored pages. More than one when pages were stored under another Bluetooth ID.
    /// Kept until the records change: while the ID is not settled, each page that arrives asks for them.
    var deviceIDs: Set<String> {
        lock.lock(); defer { lock.unlock() }
        if let knownDeviceIDs { return knownDeviceIDs }
        let ids = Set(recordsByIdentity.keys.lazy.map(\.deviceID))
        deviceIDScans += 1
        knownDeviceIDs = ids
        return ids
    }

    /// Grows when a page is stored, or turns out to be unreadable, while this ledger is open. A removed page does not
    /// count: only pages that the import already leaves out are ever removed.
    public var changeCount: Int {
        lock.lock(); defer { lock.unlock() }
        return changes
    }

    /// A page could not be read, or its saved facts are wrong: the next import must look again.
    func noteChange() { lock.withLock { changes += 1 } }

    /// Puts every page that arrived so far, and the list of pages, on the disk itself. The pendant must not be told to
    /// free pages before this has returned without an error. It can take many seconds after a long read, so it is not
    /// part of storing a page, and must not run on the main thread.
    public func flush() throws {
        let pages = lock.withLock { rewritten = []; return unflushed }
        // Pages can arrive meanwhile: the files are never changed, so only the list needs the lock.
        var folders: Set<URL> = []
        for identity in pages {
            let url = rawURL(for: identity)
            do {
                try disk.handOver(url)
            } catch {
                // Deleted by the user since: there is nothing to keep.
                if lock.withLock({ recordsByIdentity[identity] == nil }) { continue }
                throw error
            }
            var folder = url.deletingLastPathComponent()
            while folder.path.count > rootURL.path.count, folders.insert(folder).inserted { folder.deleteLastPathComponent() }
        }
        for folder in folders { try disk.handOver(folder) }

        lock.lock(); defer { lock.unlock() }
        let lists = [ledgerURL, journalURL].filter { FileManager.default.fileExists(atPath: $0.path) }
        for list in lists { try disk.handOver(list) }
        // Last, because it also writes out everything above.
        try disk.writeOut(rootURL)
        unflushed.subtract(pages.subtracting(rewritten))
        flushed.formUnion(pages.subtracting(rewritten))
    }

    /// The page has a record with these bytes. Unlike `stillStored`, a page that could not be read as a page counts too.
    func holds(_ record: PendantPageRecord) -> Bool {
        lock.withLock { recordsByIdentity[record.identity]?.rawPageHash == record.rawPageHash }
    }

    /// The record of a page that the pendant still has but did not send whole. The next `flush` includes it.
    func recordToFree(for identity: PendantPageIdentity) -> PendantPageRecord? {
        lock.withLock {
            guard let record = recordsByIdentity[identity] else { return nil }
            if !flushed.contains(identity) { unflushed.insert(identity) }
            return record
        }
    }

    /// Reads the file of the page now and compares its hash with the record.
    func hasGoodFile(_ record: PendantPageRecord) -> Bool {
        guard holds(record), let bytes = try? Data(contentsOf: rawURL(for: record.identity), options: .uncached) else { return false }
        return Self.sha256Hex(bytes) == record.rawPageHash
    }

    func stillStored(_ records: [PendantPageRecord]) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return records.allSatisfy { record in
            guard let current = recordsByIdentity[record.identity] else { return false }
            return current.state != .failed && current.rawPageHash == record.rawPageHash
        }
    }

    public func record(for identity: PendantPageIdentity) -> PendantPageRecord? {
        lock.lock(); defer { lock.unlock() }
        return recordsByIdentity[identity]
    }

    public func rawPageURL(for identity: PendantPageIdentity) throws -> URL {
        try Self.validate(identity)
        return rawURL(for: identity)
    }

    @discardableResult
    public func ingest(_ payload: Data, for identity: PendantPageIdentity, receivedAt: Date = Date()) throws -> PendantPageIngestResult {
        try Self.validate(identity)
        let hash = Self.sha256Hex(payload)
        lock.lock(); defer { lock.unlock() }

        if let existing = recordsByIdentity[identity] {
            guard existing.rawPageHash == hash else {
                if let completed = try completeCutOffPage(existing, with: payload, hash: hash, receivedAt: receivedAt) { return .stored(completed) }
                if isReleased(payload, identity: identity, hash: hash) {
                    if !flushed.contains(identity) { unflushed.insert(identity) }
                    return .duplicate(existing)
                }
                try rejectClash(payload, identity: identity, existingHash: existing.rawPageHash, hash: hash, receivedAt: receivedAt)
            }
            try ensureRawPage(payload, identity: identity, hash: hash, receivedAt: receivedAt)
            if !flushed.contains(identity) { unflushed.insert(identity) }
            return .duplicate(existing)
        }

        try ensureRawPage(payload, identity: identity, hash: hash, receivedAt: receivedAt)
        let record = PendantPageRecord(identity: identity, rawPageHash: hash, receivedAt: receivedAt, state: .received, verification: .pending)
        recordsByIdentity[identity] = record
        do {
            try appendToJournal(record)
        } catch {
            recordsByIdentity.removeValue(forKey: identity)
            throw error
        }
        unflushed.insert(identity)
        changes += 1
        return .stored(record)
    }

    /// Permanently removes pages and their raw files. Only for an explicit, user-approved
    /// deletion: it is the one operation that destroys vault data. The ledger entry goes
    /// first, so a failure leaves orphan files at worst, never a record without its page.
    @discardableResult
    public func remove(_ identities: [PendantPageIdentity]) throws -> Int {
        for identity in identities { try Self.validate(identity) }
        lock.lock(); defer { lock.unlock() }
        let before = recordsByIdentity
        var removed: [PendantPageIdentity] = []
        for identity in identities where recordsByIdentity.removeValue(forKey: identity) != nil { removed.append(identity) }
        guard !removed.isEmpty else { return 0 }
        do {
            try persist()
        } catch {
            recordsByIdentity = before
            throw error
        }
        unflushed.subtract(removed)
        flushed.subtract(removed)
        for identity in removed { try? FileManager.default.removeItem(at: rawURL(for: identity)) }
        return removed.count
    }

    public func markVerified(_ identity: PendantPageIdentity, rawPageHash: String, audioHash: String) throws {
        lock.lock(); defer { lock.unlock() }
        guard var record = recordsByIdentity[identity] else { throw PendantPageLedgerError.missingPage(identity) }
        guard record.rawPageHash == rawPageHash else {
            throw PendantPageLedgerError.rawPageHashMismatch(expected: record.rawPageHash, supplied: rawPageHash)
        }
        record.state = .verified
        record.verification = .verified(rawPageHash: rawPageHash, audioHash: audioHash)
        try replaceAndPersist(record)
    }

    public func markFailed(_ identity: PendantPageIdentity, reason: String) throws {
        lock.lock(); defer { lock.unlock() }
        guard var record = recordsByIdentity[identity] else { throw PendantPageLedgerError.missingPage(identity) }
        let failed = SyncVerification.failed(reason: reason)
        // The pendant sends an unreadable page again at every sync. It is noted once.
        guard record.state != .failed || record.verification != failed else { return }
        record.state = .failed
        record.verification = failed
        changes += 1
        try replaceAndPersist(record)
    }

    public func permitsDeviceCleanup(for identity: PendantPageIdentity) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return recordsByIdentity[identity]?.permitsDeviceCleanup ?? false
    }

    public static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func ensureRawPage(_ payload: Data, identity: PendantPageIdentity, hash: String, receivedAt: Date) throws {
        let url = rawURL(for: identity)
        if FileManager.default.fileExists(atPath: url.path) {
            let existing = try Data(contentsOf: url)
            let existingHash = Self.sha256Hex(existing)
            if existingHash == hash { return }
            if recordsByIdentity[identity] != nil {
                // A damaged copy of this very page: its record has the hash of the page that arrived, so the page repairs it.
                // Bytes that are not the beginning of the page are kept, because nobody knows what they are.
                if !Self.isCutOff(existing, from: payload) {
                    let folder = rootURL.appendingPathComponent("damaged-pages", isDirectory: true)
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    try existing.write(to: folder.appendingPathComponent(clashFileName(identity, hash: existingHash)), options: .atomic)
                }
                changes += 1
            } else if !Self.isCutOff(existing, from: payload) {
                // Without a record: the beginning of this page is replaced below. Any other file can be a different page.
                try rejectClash(payload, identity: identity, existingHash: existingHash, hash: hash, receivedAt: receivedAt)
            }
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try payload.write(to: url, options: .atomic)
        flushed.remove(identity)
        rewritten.insert(identity)
    }

    /// After a power loss a file can hold only the beginning of its page, or nothing, and opening the ledger gives it a
    /// record with the hash of those bytes. When the whole page arrives, it takes the place of the beginning: it holds the
    /// same bytes, so nothing is lost. The new record starts again as received, so nothing that was found out about the old
    /// bytes counts for the new ones. Nil when the stored bytes are not the beginning of this page, or not what the record says.
    /// The file comes first. If the app stops before the record is written, the file is whole and the record old; the
    /// pendant still has the page, because `ingest` did not return, and its next arrival ends here again.
    private func completeCutOffPage(_ old: PendantPageRecord, with payload: Data, hash: String, receivedAt: Date) throws -> PendantPageRecord? {
        let url = rawURL(for: old.identity)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let stored = try Data(contentsOf: url) // a read error is not a clash
        if stored != payload {
            guard Self.isCutOff(stored, from: payload), Self.sha256Hex(stored) == old.rawPageHash else { return nil }
            try payload.write(to: url, options: .atomic)
        }
        flushed.remove(old.identity)
        rewritten.insert(old.identity)
        // A record that says "whole" beside a file that is still short could never be repaired, so this waits for the drive.
        try disk.handOver(url)
        try disk.writeOut(url.deletingLastPathComponent())
        let record = PendantPageRecord(identity: old.identity, rawPageHash: hash, receivedAt: receivedAt, state: .received, verification: .pending)
        try replaceAndPersist(record)
        unflushed.insert(old.identity)
        changes += 1
        return record
    }

    private static func isCutOff(_ stored: Data, from page: Data) -> Bool { stored.count < page.count && page.starts(with: stored) }

    /// Keeps a page whose name belongs to another page beside that one, and then throws. The pendant sends the page again at
    /// every full read, so a copy that is already there and whole is left alone.
    private func rejectClash(_ payload: Data, identity: PendantPageIdentity, existingHash: String, hash: String, receivedAt: Date) throws -> Never {
        let url = conflictingPagesFolder.appendingPathComponent(clashFileName(identity, hash: hash))
        if (try? Data(contentsOf: url)) != payload {
            do {
                try FileManager.default.createDirectory(at: conflictingPagesFolder, withIntermediateDirectories: true)
                try payload.write(to: url, options: .atomic)
            } catch {
                throw PendantConflictNotKept(identity: identity, writeError: error)
            }
        }
        logConflict(url.lastPathComponent, identity: identity, existingHash: existingHash, hash: hash, at: receivedAt)
        throw PendantPageLedgerError.payloadCollision(identity: identity, existingHash: existingHash, incomingHash: hash)
    }

    /// So that a person can tell which page a file is. The page is already kept, so a failure to write the line is ignored;
    /// the next time the page arrives, it is tried again.
    private func logConflict(_ name: String, identity: PendantPageIdentity, existingHash: String, hash: String, at date: Date) {
        let url = conflictingPagesFolder.appendingPathComponent(Self.conflictLogName)
        if let log = try? String(contentsOf: url, encoding: .utf8), log.contains("file=\(name) ") { return }
        let line = Data(("\(date.formatted(.iso8601)) file=\(name) device=\(identity.deviceID) session=\(identity.sessionID) run=\(identity.runID) "
            + "sequence=\(identity.sequence) index=\(identity.pageIndex) stored=\(existingHash) kept=\(hash)\n").utf8)
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: line)
        } else {
            try? line.write(to: url)
        }
    }

    private func replaceAndPersist(_ record: PendantPageRecord) throws {
        let old = recordsByIdentity[record.identity]
        recordsByIdentity[record.identity] = record
        do {
            try appendToJournal(record)
        } catch {
            recordsByIdentity[record.identity] = old
            throw error
        }
    }

    /// Writes the whole list as the snapshot and starts a new, empty journal.
    private func persist() throws {
        let document = Document(version: 1, records: recordsByIdentity.values.sorted { $0.receivedAt < $1.receivedAt })
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(document)
        // The new snapshot must be on the disk itself before it replaces the old one and the journal goes.
        let new = ledgerURL.appendingPathExtension("new")
        try data.write(to: new)
        try disk.writeOut(new)
        guard rename(new.path, ledgerURL.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        try disk.writeOut(rootURL)
        try? FileManager.default.removeItem(at: journalURL)
        journalLines = 0
    }

    /// Adds one line to the journal (a changed page replaces its earlier line when read back).
    private func appendToJournal(_ record: PendantPageRecord) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var line = try encoder.encode(record)
        line.append(UInt8(ascii: "\n"))
        if !FileManager.default.fileExists(atPath: journalURL.path) {
            guard FileManager.default.createFile(atPath: journalURL.path, contents: nil) else { throw PendantPageLedgerError.invalidLedger }
        }
        let handle = try FileHandle(forWritingTo: journalURL)
        defer { try? handle.close() }
        try handle.seekToEnd()
        if journalEndsInsideALine { line.insert(UInt8(ascii: "\n"), at: line.startIndex) }
        journalEndsInsideALine = true
        try handle.write(contentsOf: line)
        journalEndsInsideALine = false
        journalLines += 1
        if journalLines >= journalCompactionThreshold { try? persist() }
    }

    /// A raw page file with no record means the app stopped between writing the page and noting it. The page is
    /// real (the pendant may already have freed it), so it gets a record: the file's own hash, received when the
    /// file was written.
    private func recoverOrphanedRawPages() {
        guard let files = FileManager.default.enumerator(at: rawPagesURL, includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey]) else { return }
        let basePath = rawPagesURL.path + "/"
        for case let url as URL in files where url.pathExtension == "raw" {
            let relative = url.standardizedFileURL.path.hasPrefix(basePath) ? String(url.standardizedFileURL.path.dropFirst(basePath.count)) : ""
            let parts = relative.split(separator: "/").map(String.init)
            guard parts.count == 4, let name = parts.last?.dropLast(4).split(separator: "-"), name.count == 2,
                  let sequence = Int(name[0]), let pageIndex = Int(name[1]) else { continue }
            let identity = PendantPageIdentity(deviceID: parts[0], sessionID: parts[1], runID: parts[2], sequence: sequence, pageIndex: pageIndex)
            guard recordsByIdentity[identity] == nil, (try? Self.validate(identity)) != nil, let data = try? Data(contentsOf: url) else { continue }
            let received = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
            let record = PendantPageRecord(identity: identity, rawPageHash: Self.sha256Hex(data), receivedAt: received, state: .received, verification: .pending)
            recordsByIdentity[identity] = record
            try? appendToJournal(record)
        }
    }

    private func rawURL(for identity: PendantPageIdentity) -> URL { Self.rawURL(for: identity, in: rawPagesURL) }

    private static func rawURL(for identity: PendantPageIdentity, in rawPagesURL: URL) -> URL {
        rawPagesURL
            .appendingPathComponent(identity.deviceID, isDirectory: true)
            .appendingPathComponent(identity.sessionID, isDirectory: true)
            .appendingPathComponent(identity.runID, isDirectory: true)
            .appendingPathComponent("\(identity.sequence)-\(identity.pageIndex).raw")
    }

    /// Made one time: opening a ledger checks three identifiers of each page, character by character.
    private static let safeCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))

    /// Each identifier of a page is the name of a folder.
    static func isSafeIdentifier(_ value: String) -> Bool {
        !value.isEmpty && value != "." && value != ".."
            && value.unicodeScalars.allSatisfy { safeCharacters.contains($0) }
    }

    private static func validate(_ identity: PendantPageIdentity) throws {
        for value in [identity.deviceID, identity.sessionID, identity.runID] {
            guard isSafeIdentifier(value) else { throw PendantPageLedgerError.unsafeIdentifier(value) }
        }
        guard identity.sequence >= 0 else { throw PendantPageLedgerError.invalidSequence }
        guard identity.pageIndex >= 0 else { throw PendantPageLedgerError.invalidPageIndex }
    }
}
