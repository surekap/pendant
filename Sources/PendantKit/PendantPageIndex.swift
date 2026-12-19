import Foundation

/// What the pipeline needs to know about a stored page without reading it again: when it was recorded, how much
/// audio it carries, and whether it can be used. Kept beside the vault in `page-index.json`.
struct PendantPageFacts: Codable, Equatable {
    var hash: String
    /// Size and modification time of the raw file when it was read: a changed file is read again.
    var size: Int
    var modifiedMilliseconds: Int
    var timestamp: UInt64?
    var bootUptime: UInt64?
    /// Samples in each packet the assembler keeps (see `PendantSessionAssembler.keptPackets`).
    var sampleCounts: [Int]
    var didStart: Bool
    var didStop: Bool
    /// Why the page cannot be used ("hash:<actual hash>" or "parse:<reason>"); nil when it can.
    var problem: String?
}

/// Pages never change once stored, so what was learned from one is kept: a sync, a cut or a merge then reads only the
/// pages it has not seen, instead of every page in the vault. An entry is trusted while the ledger's hash for the page
/// and the raw file's size and modification time are unchanged.
enum PendantPageIndex {
    private struct Document: Codable {
        var version = 2
        var entries: [String: PendantPageFacts]
    }

    /// Older versions saved this when a file could not be read once. It says nothing about the page.
    private static let unreadable = "parse:file unreadable"

    /// How many raw page files have been read to fill the index, for tests.
    private static let readLock = NSLock()
    nonisolated(unsafe) private static var reads = 0
    static var rawReadCount: Int { readLock.lock(); defer { readLock.unlock() }; return reads }
    static func noteRawReads(_ count: Int) { readLock.lock(); reads += count; readLock.unlock() }

    private static func fileURL(_ ledger: PendantPageLedger) -> URL { ledger.rootDirectory.appendingPathComponent("page-index.json") }

    private static func load(_ ledger: PendantPageLedger) -> Document {
        (try? JSONDecoder().decode(Document.self, from: Data(contentsOf: fileURL(ledger)))).flatMap { $0.version == 2 ? $0 : nil } ?? Document(entries: [:])
    }

    /// Facts for the given records. Pages the index does not know, or whose file changed, are read once (in parallel),
    /// hash-checked against the ledger and parsed. A page whose file is gone, or cannot be read now, is left out of the
    /// result. Nothing is saved about it, and the next import tries again.
    /// With `checkingFiles` false, the files of pages the index knows are not looked at.
    static func facts(for records: [PendantPageRecord], ledger: PendantPageLedger, parser: FlashPageParser, checkingFiles: Bool = true) -> [PendantPageIdentity: PendantPageFacts] {
        var document = load(ledger)
        document.entries = document.entries.filter { $0.value.problem != unreadable }
        var stats: [PendantPageIdentity: (size: Int, modified: Int)] = [:]
        var keys: [PendantPageIdentity: String] = [:]
        for record in records {
            let identity = record.identity
            if !checkingFiles, let key = Optional(identity.stableKey), let entry = document.entries[key], entry.hash == record.rawPageHash {
                stats[identity] = (entry.size, entry.modifiedMilliseconds)
                keys[identity] = key
                continue
            }
            guard let url = try? ledger.rawPageURL(for: identity),
                  let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let size = (attributes[.size] as? NSNumber)?.intValue, let modified = attributes[.modificationDate] as? Date else { continue }
            stats[identity] = (size, Int(modified.timeIntervalSince1970 * 1_000))
            keys[identity] = identity.stableKey
        }

        let stale = records.filter { record in
            guard let stat = stats[record.identity], let entry = document.entries[keys[record.identity]!] else { return stats[record.identity] != nil }
            return entry.hash != record.rawPageHash || entry.size != stat.size || entry.modifiedMilliseconds != stat.modified
        }
        var changed = !stale.isEmpty
        if !stale.isEmpty {
            var read = [PendantPageFacts?](repeating: nil, count: stale.count)
            let lock = NSLock()
            DispatchQueue.concurrentPerform(iterations: stale.count) { index in
                let record = stale[index]
                let stat = stats[record.identity]!
                let facts = readFacts(record, size: stat.size, modified: stat.modified, ledger: ledger, parser: parser)
                lock.lock(); read[index] = facts; lock.unlock()
            }
            for (record, facts) in zip(stale, read) { document.entries[keys[record.identity]!] = facts }
            if read.contains(where: { $0 == nil }) { ledger.noteChange() }
            readLock.lock(); reads += stale.count; readLock.unlock()
        }
        let live = Set(keys.values)
        if document.entries.keys.contains(where: { !live.contains($0) }) {
            document.entries = document.entries.filter { live.contains($0.key) }
            changed = true
        }
        if changed, let data = try? JSONEncoder().encode(document) { try? data.write(to: fileURL(ledger), options: .atomic) }

        var result: [PendantPageIdentity: PendantPageFacts] = [:]
        for record in records { if let key = keys[record.identity], let entry = document.entries[key] { result[record.identity] = entry } }
        return result
    }

    /// Forgets pages, so the next call reads them again (for a page that turned out to be unreadable after all).
    static func forget(_ identities: [PendantPageIdentity], ledger: PendantPageLedger) {
        var document = load(ledger)
        for identity in identities { document.entries.removeValue(forKey: identity.stableKey) }
        if let data = try? JSONEncoder().encode(document) { try? data.write(to: fileURL(ledger), options: .atomic) }
        ledger.noteChange()
    }

    /// Nil when the file cannot be read: that can be different the next time.
    private static func readFacts(_ record: PendantPageRecord, size: Int, modified: Int, ledger: PendantPageLedger, parser: FlashPageParser) -> PendantPageFacts? {
        func facts(problem: String?, summary: FlashPageSummary? = nil, kept: [Int] = [], start: Bool = false, stop: Bool = false) -> PendantPageFacts {
            PendantPageFacts(hash: record.rawPageHash, size: size, modifiedMilliseconds: modified, timestamp: summary?.timestamp,
                             bootUptime: summary?.bootUptime, sampleCounts: kept, didStart: start, didStop: stop, problem: problem)
        }
        guard let url = try? ledger.rawPageURL(for: record.identity), let data = try? Data(contentsOf: url) else { return nil }
        let actual = PendantPageLedger.sha256Hex(data)
        guard actual == record.rawPageHash else { return facts(problem: "hash:\(actual)") }
        do {
            let summary = try parser.decode(data)
            let page = PendantSessionPage(identity: record.identity, summary: summary)
            var ignored: [PendantSessionDiagnostic] = []
            let kept = PendantSessionAssembler.keptPackets(in: page, diagnostics: &ignored).compactMap(OpusDecoder.sampleCount(of:))
            let audio = summary.chunks.compactMap(\.audioData)
            return facts(problem: nil, summary: summary, kept: kept,
                         start: audio.contains { $0.didStartRecording == true }, stop: audio.contains { $0.didStopRecording == true })
        } catch {
            return facts(problem: "parse:\(error)")
        }
    }
}
