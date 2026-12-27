import Foundation
import PendantKit

/// A conversation whose pages are on this iPhone, and which the Mac has not imported yet.
struct LocalRecording: Identifiable, Equatable, Sendable {
    /// The name of its first page.
    let id: String
    /// The earliest and the latest clock of its sound, also when the clock was set back.
    let start: Date
    let end: Date
    /// In the order of the Pendant.
    let pages: [PendantPageIdentity]
    /// Seconds of sound in the pages.
    let audio: TimeInterval

    var span: DateInterval { DateInterval(start: start, end: max(start, end)) }
}

/// Finds them. It remembers what it read from each page, so a look reads only the new ones.
actor LocalRecordings {
    struct Fact: Equatable, Sendable { let time: Date?, audio: TimeInterval }
    /// The same gap as on the Mac. The Mac decides later: there the conversation can also be cut in another way.
    static let gap = TimeInterval(PendantSessionAssembler.defaultEncounterGapMilliseconds) / 1_000
    /// Less sound than this is noise.
    static let shortest: TimeInterval = 1

    private var facts: [PendantPageIdentity: (hash: String, fact: Fact)] = [:]

    /// `imported`: "<session>/<run>" and the highest page index that the Mac's import has seen.
    func find(in ledger: PendantPageLedger, imported: [String: Int]) -> [LocalRecording] {
        let parser = try? FlashPageParser()
        let records = ledger.records.filter { $0.identity.pageIndex > imported["\($0.identity.sessionID)/\($0.identity.runID)"] ?? -1 }
        var kept: [PendantPageIdentity: (hash: String, fact: Fact)] = [:]
        for record in records {
            if let known = facts[record.identity], known.hash == record.rawPageHash { kept[record.identity] = known; continue }
            guard let parser, let file = try? ledger.rawPageURL(for: record.identity), let data = try? Data(contentsOf: file), let page = try? parser.decode(data) else { continue }
            kept[record.identity] = (record.rawPageHash, Self.fact(of: page, identity: record.identity))
        }
        facts = kept
        return Self.group(records.compactMap { record in kept[record.identity].map { (record.identity, $0.fact) } })
    }

    static func fact(of page: FlashPageSummary, identity: PendantPageIdentity) -> Fact {
        let sessions = PendantSessionAssembler().assemble([PendantSessionPage(identity: identity, summary: page)]).sessions
        let samples = sessions.flatMap(\.contributions).flatMap(\.sampleCounts).reduce(0, +)
        return Fact(time: page.timestamp.map { Date(timeIntervalSince1970: Double($0) / 1_000) }, audio: Double(samples) / Double(OpusDecoder.sampleRate))
    }

    /// The clock and the length of each page. It throws when a page cannot be read.
    static func facts(of pages: [PendantPageIdentity], in ledger: PendantPageLedger) throws -> [Fact] {
        let parser = try FlashPageParser()
        return try pages.map { try Task.checkCancellation(); return fact(of: try parser.decode(Data(contentsOf: ledger.rawPageURL(for: $0))), identity: $0) }
    }

    /// The page index grows over all sessions of the Pendant, so it gives the order.
    static func group(_ pages: [(PendantPageIdentity, Fact)]) -> [LocalRecording] {
        var found: [LocalRecording] = [], current: [PendantPageIdentity] = []
        var start = Date.distantPast, end = Date.distantPast, latest = Date.distantPast, audio: TimeInterval = 0
        func close() {
            if let first = current.first, audio >= shortest { found.append(LocalRecording(id: PageName.text(for: first), start: start, end: latest, pages: current, audio: audio)) }
            (current, audio) = ([], 0)
        }
        for (identity, fact) in pages.sorted(by: { ($0.0.pageIndex, $0.0.sequence) < ($1.0.pageIndex, $1.0.sequence) }) where fact.audio > 0 {
            // A page without a time belongs to the one before.
            let time = fact.time ?? end
            if !current.isEmpty, abs(time.timeIntervalSince(end)) > gap { close() }
            if current.isEmpty {
                guard fact.time != nil else { continue }
                (start, latest) = (time, time)
            }
            current.append(identity)
            audio += fact.audio
            end = time.addingTimeInterval(fact.audio)
            (start, latest) = (min(start, time), max(latest, end))
        }
        close()
        return found
    }

    /// A WAV file with the sound of these pages.
    /// They are large (115 MB for an hour), so only this one and `playing` stay in the folder.
    static func export(_ pages: [PendantPageIdentity], from ledger: PendantPageLedger, to folder: URL, playing: URL? = nil, free: Int64? = FreeDisk.bytes(at: Storage.library)) throws -> URL {
        clean(folder, keep: playing)
        // 16000 samples of 2 bytes a second. The space for new pages must stay.
        let bytes = Int64(Double(pages.count) * FreeingGate.secondsOfAPage * 32_000)
        guard free.map({ $0 - bytes >= spaceForPages }) ?? true else { throw PlayerProblem(text: "The iPhone has not enough free space to play this now.") }
        let parser = try FlashPageParser()
        let parts = try pages.map { PendantSessionPage(identity: $0, summary: try parser.decode(Data(contentsOf: ledger.rawPageURL(for: $0)))) }
        // One conversation, also where the assembler would cut it.
        let contributions = PendantSessionAssembler(encounterGapMilliseconds: .max / 4).assemble(parts).sessions.flatMap(\.contributions)
            .sorted { ($0.identity.pageIndex, $0.identity.sequence) < ($1.identity.pageIndex, $1.identity.sequence) }
        let session = PendantSessionManifest(index: 0, contributions: contributions, openingBoundary: nil, closingBoundary: nil)
        let name = "own-" + String(PendantPageLedger.sha256Hex(Data(pages.map { PageName.text(for: $0) }.joined().utf8)).prefix(24))
        return try DecodedSessionExporter(rootURL: folder).export(session, sessionID: name).wavURL
    }

    static let spaceForPages: Int64 = 1_000_000_000

    static func clean(_ folder: URL, keep: URL? = nil) {
        for file in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] where !(keep.map { file.lastPathComponent == $0.lastPathComponent || $0.path.contains("/\(file.lastPathComponent)/") } ?? false) {
            try? FileManager.default.removeItem(at: file)
        }
    }
}
