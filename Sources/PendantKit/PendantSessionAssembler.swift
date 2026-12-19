import Foundation

/// One parsed page and its immutable pendant identity, supplied to the assembler.
public struct PendantSessionPage: Equatable, Sendable {
    public let identity: PendantPageIdentity
    public let summary: FlashPageSummary

    public init(identity: PendantPageIdentity, summary: FlashPageSummary) {
        self.identity = identity
        self.summary = summary
    }
}

/// A page's usable encoded audio contribution. `encodedOpusBytes` are copied
/// directly from parsed codec fields; they are never decoded or transformed.
public struct PendantSessionPageContribution: Equatable, Sendable {
    public let identity: PendantPageIdentity
    public let timestamp: UInt64?
    public let encodedOpusBytes: [Data]
    /// How many samples each packet decodes to, read from the packet headers (packets that are not valid Opus are left out).
    public let sampleCounts: [Int]

    public init(identity: PendantPageIdentity, timestamp: UInt64?, encodedOpusBytes: [Data]) {
        self.identity = identity
        self.timestamp = timestamp
        self.encodedOpusBytes = encodedOpusBytes
        self.sampleCounts = encodedOpusBytes.compactMap(OpusDecoder.sampleCount(of:))
    }

    /// A contribution known only from stored facts about the page, with no audio bytes: enough to place the page in
    /// an encounter and in the audio, not to decode it.
    init(identity: PendantPageIdentity, timestamp: UInt64?, sampleCounts: [Int]) {
        self.identity = identity
        self.timestamp = timestamp
        self.encodedOpusBytes = []
        self.sampleCounts = sampleCounts
    }
}

public enum PendantSessionBoundary: Equatable, Sendable {
    case recordingStarted(PendantPageIdentity)
    case recordingStopped(PendantPageIdentity)
    case timestampGap(previous: PendantPageIdentity, next: PendantPageIdentity)
    /// The user cut the recording here.
    case manualSplit(PendantPageIdentity)
    /// The user deleted what was recorded just before this page.
    case afterDeletedPage(PendantPageIdentity)
}

public enum PendantSessionDiagnostic: Equatable, Sendable {
    case missingTimestamp(PendantPageIdentity)
    case encryptedAudioUnavailable(PendantPageIdentity)
    case unsupportedCodec(PendantPageIdentity, codecType: UInt64)
    case invalidOpusFrameCount(PendantPageIdentity, numFrames: UInt64?)
}

public struct PendantSessionManifest: Equatable, Sendable {
    public let index: Int
    public let contributions: [PendantSessionPageContribution]
    public let openingBoundary: PendantSessionBoundary?
    public let closingBoundary: PendantSessionBoundary?

    public init(index: Int, contributions: [PendantSessionPageContribution], openingBoundary: PendantSessionBoundary?, closingBoundary: PendantSessionBoundary?) {
        self.index = index
        self.contributions = contributions
        self.openingBoundary = openingBoundary
        self.closingBoundary = closingBoundary
    }
}

public struct PendantSessionAssembly: Equatable, Sendable {
    public let sessions: [PendantSessionManifest]
    public let diagnostics: [PendantSessionDiagnostic]

    public init(sessions: [PendantSessionManifest], diagnostics: [PendantSessionDiagnostic]) {
        self.sessions = sessions
        self.diagnostics = diagnostics
    }
}

/// Pure assembly of parsed page summaries. It does not access storage, decode
/// audio, communicate with a pendant, or alter raw page data.
public struct PendantSessionAssembler: Sendable {
    /// Default gap that closes one encounter and opens the next. The firmware mints
    /// a new sessionID per voice-activity burst, so within a real wearing session
    /// bursts sit a few seconds apart; 2 minutes comfortably separates that from a
    /// genuine pause between encounters. Fitted against on-device data (largest
    /// intra-encounter gap observed: 3.9 min), so it is a tuning knob, not a fact.
    public static let defaultEncounterGapMilliseconds: UInt64 = 2 * 60 * 1_000

    private let encounterGapMilliseconds: UInt64
    private let forcedSplitKeys: Set<String>
    private let suppressedSplitKeys: Set<String>

    /// `forcedSplitKeys` are page keys (`PendantPageIdentity.stableKey`) where a new encounter always
    /// starts; `suppressedSplitKeys` are pages where a silence gap does not start one. Both come from
    /// the user's cuts and joins (`ConversationBoundaries`).
    public init(
        encounterGapMilliseconds: UInt64 = Self.defaultEncounterGapMilliseconds,
        forcedSplitKeys: Set<String> = [],
        suppressedSplitKeys: Set<String> = []
    ) {
        self.encounterGapMilliseconds = encounterGapMilliseconds
        self.forcedSplitKeys = forcedSplitKeys
        self.suppressedSplitKeys = suppressedSplitKeys
    }

    /// `deleted` are pages the user deleted, in `pages` or already gone. They are left out, and what lies before and
    /// after one of them is never in the same encounter, also when the gap is short or the user joined them before.
    /// A page in `notDeleted` stays, although a deleted page had the same number.
    public func assemble(_ pages: [PendantSessionPage], deleted: [DeletedPage] = [], notDeleted: Set<PendantPageIdentity> = []) -> PendantSessionAssembly {
        let grouped = Dictionary(grouping: pages, by: GroupKey.init)
        var sessions: [PendantSessionManifest] = []
        var diagnostics: [PendantSessionDiagnostic] = []

        let deletedByDevice = Dictionary(grouping: deleted, by: \.identity.deviceID)
        for key in grouped.keys.sorted() {
            let result = assembleGroup(grouped[key] ?? [], deleted: deletedByDevice[key.deviceID] ?? [], notDeleted: notDeleted)
            diagnostics.append(contentsOf: result.diagnostics)
            for session in result.sessions {
                sessions.append(PendantSessionManifest(
                    index: sessions.count,
                    contributions: session.contributions,
                    openingBoundary: session.openingBoundary,
                    closingBoundary: session.closingBoundary
                ))
            }
        }
        return PendantSessionAssembly(sessions: sessions, diagnostics: diagnostics)
    }

    /// A group is one device's pages, spanning many firmware bursts. Only a
    /// timestamp gap splits it into encounters; `didStartRecording`/`didStopRecording`
    /// fire once per burst on real firmware and are recorded as provenance on the
    /// opening/closing page of an encounter, never as a split trigger.
    private func assembleGroup(_ pages: [PendantSessionPage], deleted: [DeletedPage], notDeleted: Set<PendantPageIdentity>) -> PendantSessionAssembly {
        let effective = Self.effectiveTimestamps(pages)
        let gone = Set(deleted.map(\.identity)).subtracting(notDeleted)
        let ordered = pages.filter { !gone.contains($0.identity) }
            .map { (page: $0, position: PendantPagePosition($0.identity, time: effective[$0.identity])) }
            .sorted { $0.position < $1.position }
        let deletedPositions = deleted.map { PendantPagePosition($0.identity, time: $0.time) }.sorted()
        var nextDeleted = 0
        var sessions: [PendantSessionManifest] = []
        var diagnostics: [PendantSessionDiagnostic] = []
        var contributions: [PendantSessionPageContribution] = []
        var openingBoundary: PendantSessionBoundary?
        var pendingClosing: PendantSessionBoundary?
        var previous: PendantSessionPage?

        /// True when a deleted page lies between the last page and this one. Pages come in order, so one pass is enough.
        func passesDeletedPage(before position: PendantPagePosition) -> Bool {
            let start = nextDeleted
            while nextDeleted < deletedPositions.count, deletedPositions[nextDeleted] < position { nextDeleted += 1 }
            return nextDeleted > start
        }

        func finish(_ closingBoundary: PendantSessionBoundary?) {
            guard !contributions.isEmpty else { return }
            sessions.append(PendantSessionManifest(
                index: sessions.count,
                contributions: contributions,
                openingBoundary: openingBoundary,
                closingBoundary: closingBoundary
            ))
            contributions = []
            openingBoundary = nil
            pendingClosing = nil
        }

        for (page, position) in ordered {
            let afterDeleted = passesDeletedPage(before: position)
            let audio = page.summary.chunks.compactMap(\.audioData)
            let hasStart = audio.contains { $0.didStartRecording == true }
            let hasStop = audio.contains { $0.didStopRecording == true }
            if page.summary.timestamp == nil { diagnostics.append(.missingTimestamp(page.identity)) }

            if let previous {
                let key = forcedSplitKeys.isEmpty && suppressedSplitKeys.isEmpty ? nil : page.identity.stableKey
                let forced = key.map(forcedSplitKeys.contains) ?? false
                var gap = false
                let previousTimestamp = effective[previous.identity], timestamp = effective[page.identity]
                if let previousTimestamp, let timestamp {
                    if timestamp >= previousTimestamp, timestamp - previousTimestamp >= encounterGapMilliseconds {
                        gap = !(key.map(suppressedSplitKeys.contains) ?? false)
                    }
                } else if (previousTimestamp == nil) != (timestamp == nil) {
                    // Pages with no time at all and pages with one are not the same stretch of recording; without
                    // this split an untimed page could join two encounters.
                    gap = !(key.map(suppressedSplitKeys.contains) ?? false)
                }
                if forced || gap || afterDeleted {
                    let boundary: PendantSessionBoundary = forced
                        ? .manualSplit(page.identity)
                        : afterDeleted ? .afterDeletedPage(page.identity)
                        : .timestampGap(previous: previous.identity, next: page.identity)
                    finish(pendingClosing ?? boundary)
                    openingBoundary = boundary
                }
            }
            if contributions.isEmpty, openingBoundary == nil, hasStart {
                openingBoundary = .recordingStarted(page.identity)
            }

            let opus = Self.keptPackets(in: page, diagnostics: &diagnostics)
            contributions.append(PendantSessionPageContribution(identity: page.identity, timestamp: page.summary.timestamp, encodedOpusBytes: opus))
            pendingClosing = hasStop ? .recordingStopped(page.identity) : pendingClosing
            previous = page
        }
        finish(pendingClosing)
        return PendantSessionAssembly(sessions: sessions, diagnostics: diagnostics)
    }

    /// The Opus packets of a page that the assembler keeps: not encrypted, codec 1, one frame each. One place decides
    /// this, for full pages and for the stored facts about them.
    static func keptPackets(in page: PendantSessionPage, diagnostics: inout [PendantSessionDiagnostic]) -> [Data] {
        var opus: [Data] = []
        for item in page.summary.chunks.compactMap(\.audioData) {
            if item.hasEncryptedCodecPayload {
                diagnostics.append(.encryptedAudioUnavailable(page.identity))
            } else if let codecType = item.codecType, codecType != 1 {
                diagnostics.append(.unsupportedCodec(page.identity, codecType: codecType))
            } else if let bytes = item.preferredEncodedAudio {
                // Real firmware leaves numFrames/codecType unset on ordinary audio
                // chunks; only treat an explicit non-1 value as invalid.
                guard item.numFrames == nil || item.numFrames == 1 else {
                    diagnostics.append(.invalidOpusFrameCount(page.identity, numFrames: item.numFrames))
                    continue
                }
                opus.append(bytes)
            }
        }
        return opus
    }

    /// A time for every page that has one to go by: its own timestamp, or the nearest one in the same burst (the page
    /// before it, else the page after it). A page in a burst with no timestamp at all gets none.
    static func effectiveTimestamps(_ pages: [PendantSessionPage]) -> [PendantPageIdentity: UInt64] {
        struct Burst: Hashable { let session: String; let run: String }
        var result: [PendantPageIdentity: UInt64] = [:]
        for (_, group) in Dictionary(grouping: pages, by: { Burst(session: $0.identity.sessionID, run: $0.identity.runID) }) {
            let sorted = group.sorted { ($0.identity.sequence, $0.identity.pageIndex) < ($1.identity.sequence, $1.identity.pageIndex) }
            var times = [UInt64?](repeating: nil, count: sorted.count)
            var last: UInt64?
            for (index, page) in sorted.enumerated() {
                if let own = page.summary.timestamp { last = own }
                times[index] = last
            }
            var next: UInt64?
            for index in sorted.indices.reversed() {
                if let own = sorted[index].summary.timestamp { next = own }
                if times[index] == nil { times[index] = next }
            }
            for (index, page) in sorted.enumerated() { if let time = times[index] { result[page.identity] = time } }
        }
        return result
    }

    private struct GroupKey: Hashable, Comparable {
        let deviceID: String

        init(_ page: PendantSessionPage) {
            deviceID = page.identity.deviceID
        }

        static func < (lhs: GroupKey, rhs: GroupKey) -> Bool { lhs.deviceID < rhs.deviceID }
    }
}

/// The place of a page among all pages of its device: a total order across bursts (and thus across sessionIDs and
/// sequence counters). By effective timestamp (pages with none first), then sessionID (numeric, since it restarts per
/// burst), then sequence, then pageIndex. Every key is compared the same way for every pair, so the order is consistent.
struct PendantPagePosition: Comparable {
    let time: UInt64
    let sessionID: String
    private let sessionNumber: Int?
    let sequence: Int
    let pageIndex: Int

    init(_ identity: PendantPageIdentity, time: UInt64?) {
        self.time = time ?? 0
        sessionID = identity.sessionID
        sessionNumber = Int(identity.sessionID)
        sequence = identity.sequence
        pageIndex = identity.pageIndex
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.time != rhs.time { return lhs.time < rhs.time }
        if let l = lhs.sessionNumber, let r = rhs.sessionNumber, l != r { return l < r }
        if lhs.sessionID != rhs.sessionID { return lhs.sessionID < rhs.sessionID }
        if lhs.sequence != rhs.sequence { return lhs.sequence < rhs.sequence }
        return lhs.pageIndex < rhs.pageIndex
    }
}
