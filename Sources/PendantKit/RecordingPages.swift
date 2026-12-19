import Crypto
import Domain
import Foundation

/// One usable page in the vault: what is needed to say which recording showed it.
struct VaultPage: Equatable, Sendable {
    let identity: PendantPageIdentity
    let key: String
    let rawPageHash: String
    /// The page's own time, if it can be trusted, and its time in the order of the pages.
    let timestamp: UInt64?
    let time: UInt64?
    /// Samples of sound. 0 for a page without sound.
    let samples: Int

    var deleted: DeletedPage { DeletedPage(identity: identity, time: time, rawPageHash: rawPageHash) }
}

/// Which pages a recording showed to the user.
enum RecordingPages: Equatable, Sendable {
    /// Exactly these pages.
    case exact([VaultPage])
    /// The clock anchors name every page with sound. `possible` are pages without sound, or without a time, that can
    /// be part of the recording too: no anchor names those.
    case matched([VaultPage], possible: [VaultPage])
    /// The saved facts do not say it with certainty. `possible` is every page that could be one of them.
    case uncertain(possible: [VaultPage])

    /// The pages that are certain, if it is certain which ones have the sound.
    var known: [VaultPage]? {
        switch self {
        case .exact(let pages), .matched(let pages, _): pages
        case .uncertain: nil
        }
    }
}

/// All usable pages of the vault in the order of the assembler, and the rules that say which recording holds which page.
/// Pure: it reads no files.
///
/// A recording's pages are those of its last import. Its audio path has the archive ID, which is a hash over exactly
/// those pages in order, so the pages are found again without the gap setting, the cuts or the joins. If a page in
/// between has arrived or become unreadable since, the hash does not fit any more; the clock anchors (one for each page
/// with sound: its time and its place in the audio) can still name every page.
struct VaultPageMap: Sendable {
    let devices: [[VaultPage]]
    private let places: [String: (device: Int, index: Int)]
    private let isDeleted: @Sendable (VaultPage) -> Bool

    init(_ pages: [VaultPage], isDeleted: @escaping @Sendable (VaultPage) -> Bool = { _ in false }) {
        let grouped = Dictionary(grouping: pages, by: \.identity.deviceID)
        devices = grouped.keys.sorted().map { device in
            grouped[device]!.map { ($0, PendantPagePosition($0.identity, time: $0.time)) }.sorted { $0.1 < $1.1 }.map(\.0)
        }
        var places: [String: (device: Int, index: Int)] = [:]
        for (device, pages) in devices.enumerated() { for (index, page) in pages.enumerated() { places[page.key] = (device, index) } }
        self.places = places
        self.isDeleted = isDeleted
    }

    /// The pages of a recording with audio, as of its last import.
    func pages(of recording: LibraryRecording) -> RecordingPages {
        if let archiveID = Self.archiveID(of: recording) {
            for start in starts(of: recording) {
                if let run = run(from: start, archiveID: archiveID, through: recording.endedAt) { return .exact(run) }
            }
        }
        if let pages = pages(fittingAnchorsOf: recording) { return .matched(pages, possible: quietPages(around: pages, of: recording)) }
        return .uncertain(possible: possiblePages(of: recording))
    }

    /// The pages whose sound a recording once had, when its audio was deleted and only the text is left. Each page is
    /// judged on its own, because some may be gone already.
    func pagesOfDeletedAudio(of recording: LibraryRecording) -> [VaultPage] {
        guard recording.mediaRelativePath == nil, case .pendant = recording.source else { return [] }
        var result = recording.pendantEncounterKey.flatMap { places[$0] }.map { [devices[$0.device][$0.index]] } ?? []
        let anchors = recording.clockAnchors
        let wanted = Dictionary(grouping: anchors.indices, by: { Self.milliseconds(anchors[$0].wallTime) })
        for pages in devices {
            let found = Dictionary(grouping: pages.filter { page in page.samples > 0 && page.timestamp.map { wanted[$0] != nil } ?? false }, by: { $0.timestamp! })
            for (time, pages) in found where pages.count == 1 && wanted[time]!.count == 1 {
                let index = wanted[time]![0]
                if index + 1 < anchors.count, !Self.fits(pages[0], from: anchors[index], to: anchors[index + 1]) { continue }
                if !result.contains(where: { $0.identity == pages[0].identity }) { result.append(pages[0]) }
            }
        }
        return result
    }

    /// The run of pages that starts at the page `key` and has this archive ID, if the vault still has it.
    func run(startingAt key: String, archiveID: String) -> [VaultPage]? {
        places[key].flatMap { run(from: $0, archiveID: archiveID, through: nil) }
    }

    // MARK: - Finding pages

    private func starts(of recording: LibraryRecording) -> [(device: Int, index: Int)] {
        if let key = recording.pendantEncounterKey { return places[key].map { [$0] } ?? [] }
        // A recording from before keys existed starts at its first page with a time.
        let time = Self.milliseconds(recording.startedAt)
        return devices.enumerated().flatMap { device, pages in
            pages.indices.filter { pages[$0].timestamp == time }.map { (device, $0) }
        }
    }

    private func run(from start: (device: Int, index: Int), archiveID: String, through end: Date?) -> [VaultPage]? {
        guard let wanted = Self.hashPrefix(of: archiveID) else { return nil }
        // No page of the recording is later than its end, so the search stops there.
        let limit = end.map { Self.milliseconds($0) + 1_000 }
        let pages = devices[start.device][start.index...].prefix { page in limit.map { (page.time ?? 0) <= $0 } ?? true }
        func search(_ pages: [VaultPage]) -> [VaultPage]? {
            var digest = SHA256()
            for (index, page) in pages.enumerated() {
                digest.update(data: PendantVaultSessionPipeline.archiveComponent(page.identity, rawPageHash: page.rawPageHash, first: index == 0))
                if digest.finalize().prefix(12).elementsEqual(wanted) { return Array(pages[...index]) }
            }
            return nil
        }
        // With deleted pages first: a crash can leave a recording whose pages are noted as deleted already.
        if let found = search(Array(pages)) { return found }
        let kept = pages.filter { !isDeleted($0) }
        return kept.count == pages.count ? nil : search(kept)
    }

    /// Every page with sound, one for each anchor, in the same order and with the same lengths. Nil unless all fit.
    private func pages(fittingAnchorsOf recording: LibraryRecording) -> [VaultPage]? {
        let anchors = recording.clockAnchors
        guard let first = anchors.first, abs(first.audioOffset) < 0.001 else { return nil }
        let times = Set(anchors.map { Self.milliseconds($0.wallTime) })
        var fitting: [[VaultPage]] = []
        for pages in devices {
            let found = pages.filter { page in page.samples > 0 && page.timestamp.map(times.contains) ?? false }
            guard !found.isEmpty else { continue }
            guard found.count == anchors.count,
                  zip(found, anchors).allSatisfy({ $0.timestamp == Self.milliseconds($1.wallTime) }),
                  anchors.indices.dropLast().allSatisfy({ Self.fits(found[$0], from: anchors[$0], to: anchors[$0 + 1]) }) else { return nil }
            fitting.append(found)
        }
        return fitting.count == 1 ? fitting[0] : nil
    }

    /// The pages that no anchor can name (silent, encrypted or without a time) and that lie in the recording, or next to
    /// it with no sound in between. Wide on purpose: it is only used to keep pages.
    private func quietPages(around matched: [VaultPage], of recording: LibraryRecording) -> [VaultPage] {
        guard let first = matched.first.flatMap({ places[$0.key] }) else { return [] }
        let pages = devices[first.device], mine = Set(matched.map(\.identity))
        func isQuiet(_ page: VaultPage) -> Bool { page.samples == 0 || page.timestamp == nil }
        var start = first.index
        while start > 0, isQuiet(pages[start - 1]) { start -= 1 }
        if let key = recording.pendantEncounterKey.flatMap({ places[$0] }), key.device == first.device { start = min(start, key.index) }
        let end = recording.endedAt.map { Self.milliseconds($0) + 1_000 } ?? .max
        return pages.enumerated().filter { index, page in
            guard isQuiet(page), !mine.contains(page.identity) else { return false }
            return page.time.map { index >= start && $0 <= end } ?? true
        }.map(\.element)
    }

    /// Wide on purpose: it is only used to keep pages.
    private func possiblePages(of recording: LibraryRecording) -> [VaultPage] {
        let times = recording.clockAnchors.map(\.wallTime) + [recording.startedAt] + (recording.endedAt.map { [$0] } ?? [])
        let from = Self.milliseconds(times.min()!.addingTimeInterval(-5)), to = Self.milliseconds(times.max()!.addingTimeInterval(5))
        let place = recording.pendantEncounterKey.flatMap { places[$0] }
        return devices.enumerated().flatMap { device, pages in
            pages.enumerated().filter { index, page in
                if let time = page.time, time >= from, time <= to { return true }
                guard let place, place.device == device, index >= place.index else { return false }
                return recording.endedAt == nil || (page.time ?? 0) <= to
            }.map(\.element)
        }
    }

    private static func fits(_ page: VaultPage, from anchor: ClockAnchor, to next: ClockAnchor) -> Bool {
        abs(next.audioOffset - anchor.audioOffset - Double(page.samples) / Double(OpusDecoder.sampleRate)) < 0.001
    }

    private static func milliseconds(_ date: Date) -> UInt64 { UInt64(max(0, (date.timeIntervalSince1970 * 1_000).rounded())) }

    /// The archive ID in `PendantAudio/<archive ID>.wav.export/audio.wav`.
    static func archiveID(of recording: LibraryRecording) -> String? {
        guard case .pendant = recording.source, let path = recording.mediaRelativePath else { return nil }
        let folder = path.split(separator: "/").dropLast().last.map(String.init) ?? ""
        return folder.hasSuffix(".wav.export") ? String(folder.dropLast(".wav.export".count)) : nil
    }

    private static func hashPrefix(of archiveID: String) -> [UInt8]? {
        let hex = Array(archiveID.dropFirst("pendant-".count))
        guard archiveID.hasPrefix("pendant-"), hex.count == 24 else { return nil }
        let bytes = stride(from: 0, to: 24, by: 2).compactMap { UInt8(String(hex[$0...$0 + 1]), radix: 16) }
        return bytes.count == 12 ? bytes : nil
    }
}

/// Who holds which page. A recording holds the pages of its audio. One whose audio was deleted holds none.
struct PageHolders {
    private let pagesByRecording: [UUID: RecordingPages]
    private var certain: [PendantPageIdentity: Int] = [:]
    private var possible: [PendantPageIdentity: Int] = [:]

    init(_ recordings: [LibraryRecording], in map: VaultPageMap) {
        var all: [UUID: RecordingPages] = [:]
        for recording in recordings where recording.mediaRelativePath != nil {
            guard case .pendant = recording.source else { continue }
            all[recording.id] = map.pages(of: recording)
        }
        pagesByRecording = all
        for pages in all.values { count(pages, by: 1) }
    }

    private mutating func count(_ pages: RecordingPages, by change: Int) {
        switch pages {
        case .exact(let pages): for page in pages { certain[page.identity, default: 0] += change }
        case .matched(let pages, let maybe):
            for page in pages { certain[page.identity, default: 0] += change }
            for page in maybe { possible[page.identity, default: 0] += change }
        case .uncertain(let pages): for page in pages { possible[page.identity, default: 0] += change }
        }
    }

    func pages(of id: UUID) -> RecordingPages? { pagesByRecording[id] }

    /// The recording is gone, or its audio is: it holds nothing any more.
    mutating func release(_ id: UUID) { if let pages = pagesByRecording[id] { count(pages, by: -1) } }

    func isHeld(_ identity: PendantPageIdentity) -> Bool { certain[identity, default: 0] > 0 }
    func mayBeHeld(_ identity: PendantPageIdentity) -> Bool { isHeld(identity) || possible[identity, default: 0] > 0 }
}
