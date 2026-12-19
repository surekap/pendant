import Crypto
import Foundation

/// A page that could not safely contribute to a session archive.
public enum PendantVaultSessionPageFailure: Equatable, Sendable {
    case failedRecord(PendantPageIdentity, reason: String)
    case rawPageUnavailable(PendantPageIdentity)
    case rawPageHashMismatch(PendantPageIdentity, expected: String, actual: String)
    case parseFailed(PendantPageIdentity, reason: String)

    public var identity: PendantPageIdentity {
        switch self {
        case .failedRecord(let identity, _), .rawPageUnavailable(let identity),
             .rawPageHashMismatch(let identity, _, _), .parseFailed(let identity, _):
            return identity
        }
    }
}

public struct PendantArchivedSession: Equatable, Sendable {
    public let manifestIndex: Int
    public let archiveID: String
    public let archive: RawOpusArchive

    public init(manifestIndex: Int, archiveID: String, archive: RawOpusArchive) {
        self.manifestIndex = manifestIndex
        self.archiveID = archiveID
        self.archive = archive
    }
}

public struct PendantSkippedEmptySession: Equatable, Sendable {
    public let manifestIndex: Int
    public let archiveID: String

    public init(manifestIndex: Int, archiveID: String) {
        self.manifestIndex = manifestIndex
        self.archiveID = archiveID
    }
}

/// One encounter that could not be decoded (corrupt packet, decoder limit, etc).
/// Reported rather than thrown so one bad encounter never blocks the rest of a sync.
public struct PendantPageAudioOffset: Equatable, Sendable {
    public let pageKey: String
    public let startSeconds: Double
    /// When the pendant stamped the page (epoch milliseconds), if it did.
    public let timestampMilliseconds: UInt64?

    public init(pageKey: String, startSeconds: Double, timestampMilliseconds: UInt64? = nil) {
        self.pageKey = pageKey
        self.startSeconds = startSeconds
        self.timestampMilliseconds = timestampMilliseconds
    }
}

public struct PendantLibraryExportedSession: Equatable, Sendable {
    public let manifestIndex: Int
    public let archiveID: String
    /// Identifies the encounter across syncs; unlike `archiveID` it does not change
    /// when later pages extend the encounter.
    public let encounterKey: String
    /// Keys of every page in the encounter; a recording imported earlier matches if its key is among them.
    public let pageKeys: Set<String>
    public let earliestTimestampMilliseconds: UInt64?
    public let latestTimestampMilliseconds: UInt64?
    /// When the first page that holds sound was recorded, or nil when that page has no time. Pages before it can be
    /// only log entries, so this, not `earliestTimestampMilliseconds`, is when the sound starts. Unlike the earliest
    /// time it is not used to find an existing recording.
    public let firstAudioTimestampMilliseconds: UInt64?
    /// Where each page starts in the audio and when it was recorded: what turns an audio offset into a time of day.
    public let pageOffsets: [PendantPageAudioOffset]
    /// Pages of this encounter's bursts that could not be used (failed, missing, altered or unreadable). They are
    /// left out of the audio; the rest of their burst is kept.
    public let lostPages: Int

    public init(
        manifestIndex: Int,
        archiveID: String,
        encounterKey: String,
        pageKeys: Set<String>,
        earliestTimestampMilliseconds: UInt64?,
        latestTimestampMilliseconds: UInt64?,
        firstAudioTimestampMilliseconds: UInt64? = nil,
        pageOffsets: [PendantPageAudioOffset] = [],
        lostPages: Int = 0
    ) {
        self.manifestIndex = manifestIndex
        self.archiveID = archiveID
        self.encounterKey = encounterKey
        self.pageKeys = pageKeys
        self.earliestTimestampMilliseconds = earliestTimestampMilliseconds
        self.latestTimestampMilliseconds = latestTimestampMilliseconds
        self.firstAudioTimestampMilliseconds = firstAudioTimestampMilliseconds
        self.pageOffsets = pageOffsets
        self.lostPages = lostPages
    }
}

/// The non-destructive result of loading a raw page vault and working out its recordings. Nothing is decoded.
public struct PendantLibrarySyncReport: Equatable, Sendable {
    public let loadedPageIdentities: [PendantPageIdentity]
    public let failedPages: [PendantVaultSessionPageFailure]
    public let diagnostics: [PendantSessionDiagnostic]
    public let exportedSessions: [PendantLibraryExportedSession]
    public let skippedEmptySessions: [PendantSkippedEmptySession]

    public init(
        loadedPageIdentities: [PendantPageIdentity],
        failedPages: [PendantVaultSessionPageFailure],
        diagnostics: [PendantSessionDiagnostic],
        exportedSessions: [PendantLibraryExportedSession],
        skippedEmptySessions: [PendantSkippedEmptySession]
    ) {
        self.loadedPageIdentities = loadedPageIdentities
        self.failedPages = failedPages
        self.diagnostics = diagnostics
        self.exportedSessions = exportedSessions
        self.skippedEmptySessions = skippedEmptySessions
    }
}

/// The non-destructive result of loading a raw page vault and archiving its usable sessions.
public struct PendantVaultSessionPipelineReport: Equatable, Sendable {
    public let loadedPageIdentities: [PendantPageIdentity]
    public let failedPages: [PendantVaultSessionPageFailure]
    public let diagnostics: [PendantSessionDiagnostic]
    public let archivedSessions: [PendantArchivedSession]
    public let skippedEmptySessions: [PendantSkippedEmptySession]

    public init(
        loadedPageIdentities: [PendantPageIdentity],
        failedPages: [PendantVaultSessionPageFailure],
        diagnostics: [PendantSessionDiagnostic],
        archivedSessions: [PendantArchivedSession],
        skippedEmptySessions: [PendantSkippedEmptySession]
    ) {
        self.loadedPageIdentities = loadedPageIdentities
        self.failedPages = failedPages
        self.diagnostics = diagnostics
        self.archivedSessions = archivedSessions
        self.skippedEmptySessions = skippedEmptySessions
    }
}

/// Loads persisted raw pages, verifies them again, and creates immutable Opus archives.
/// It never acknowledges the pendant. It modifies the raw page vault only through
/// `removePages`, for a deletion the user approved.
public struct PendantVaultSessionPipeline {
    private let ledger: PendantPageLedger
    private let parser: FlashPageParser
    private let assembler: PendantSessionAssembler

    /// `assembler` carries the encounter gap: the silence after which the next page
    /// starts a new recording.
    public init(ledger: PendantPageLedger, parser: FlashPageParser, assembler: PendantSessionAssembler = PendantSessionAssembler()) {
        self.ledger = ledger
        self.parser = parser
        self.assembler = assembler
    }

    public init(ledger: PendantPageLedger) throws {
        self.init(ledger: ledger, parser: try FlashPageParser())
    }

    public init(vaultRootURL: URL, parser: FlashPageParser, assembler: PendantSessionAssembler = PendantSessionAssembler()) throws {
        self.init(ledger: try PendantPageLedger.shared(rootURL: vaultRootURL), parser: parser, assembler: assembler)
    }

    public init(vaultRootURL: URL, assembler: PendantSessionAssembler = PendantSessionAssembler()) throws {
        try self.init(vaultRootURL: vaultRootURL, parser: FlashPageParser(), assembler: assembler)
    }

    /// Builds archives below the caller-owned root. Failed ledger records are reported and excluded;
    /// received and verified records are both eligible after their raw hash is revalidated.
    public func archive(to archiveRootURL: URL) throws -> PendantVaultSessionPipelineReport {
        let loaded = loadAndAssemble()
        let archiver = try PendantSessionArchiver(rootURL: archiveRootURL)
        var archived: [PendantArchivedSession] = []
        var skipped: [PendantSkippedEmptySession] = []
        for session in loaded.assembly.sessions {
            let archiveID = try Self.archiveID(for: session, ledger: ledger)
            do {
                let archive = try archiver.archive(session, sessionID: archiveID)
                archived.append(PendantArchivedSession(manifestIndex: session.index, archiveID: archiveID, archive: archive))
            } catch PendantSessionArchiveError.emptyEligibleOpus {
                skipped.append(PendantSkippedEmptySession(manifestIndex: session.index, archiveID: archiveID))
            }
        }
        return PendantVaultSessionPipelineReport(
            loadedPageIdentities: loaded.pages.map(\.identity),
            failedPages: loaded.failures,
            diagnostics: loaded.assembly.diagnostics,
            archivedSessions: archived,
            skippedEmptySessions: skipped
        )
    }

    /// Works out the recordings in the vault, without decoding any audio: which encounters there are, where each page
    /// sits in them and when it was recorded. An encounter's audio is made when it is first needed (`exportEncounter`),
    /// so sync stays quick and the library keeps no WAV it can rebuild.
    ///
    /// Encounters are worked out from what is known about each page (`PendantPageIndex`), so pages that were read
    /// before are not read again. Encounters with no sound are reported as skipped.
    public func describeForLibrary(skippingEncounterKeys: Set<String> = []) -> PendantLibrarySyncReport {
        let load = metadataSessions()
        var exported: [PendantLibraryExportedSession] = []
        var skipped: [PendantSkippedEmptySession] = []
        var lostByBurst: [GroupKey: Int] = [:]
        for failure in load.failures { lostByBurst[GroupKey(failure.identity), default: 0] += 1 }

        for session in load.sessions {
            // Encounters the user deleted must not come back from pages the pendant re-sent.
            if !skippingEncounterKeys.isDisjoint(with: Self.pageKeys(for: session)) { continue }
            guard let archiveID = try? Self.archiveID(for: session, ledger: ledger) else { continue }
            if session.contributions.allSatisfy({ $0.sampleCounts.isEmpty }) {
                skipped.append(PendantSkippedEmptySession(manifestIndex: session.index, archiveID: archiveID))
                continue
            }
            let timestamps = session.contributions.compactMap(\.timestamp)
            let lost = Set(session.contributions.map { GroupKey($0.identity) }).reduce(0) { $0 + (lostByBurst[$1] ?? 0) }
            exported.append(PendantLibraryExportedSession(
                manifestIndex: session.index, archiveID: archiveID, encounterKey: Self.encounterKey(for: session),
                pageKeys: Self.pageKeys(for: session),
                earliestTimestampMilliseconds: timestamps.min(), latestTimestampMilliseconds: timestamps.max(),
                firstAudioTimestampMilliseconds: session.contributions.first(where: { !$0.sampleCounts.isEmpty })?.timestamp,
                pageOffsets: Self.audioOffsets(of: session), lostPages: lost
            ))
        }
        return PendantLibrarySyncReport(
            loadedPageIdentities: load.sessions.flatMap { $0.contributions.map(\.identity) },
            failedPages: load.failures,
            diagnostics: load.diagnostics,
            exportedSessions: exported,
            skippedEmptySessions: skipped
        )
    }

    /// The WAV of one encounter (named by `archiveID`, as `describeForLibrary` reports it), made from the vault's pages
    /// if it is not already below `wavRootURL`. A page that cannot be read now is forgotten, so the next sync reports it.
    @discardableResult
    public func exportEncounter(archiveID: String, wavRootURL: URL, encounterKey: String? = nil) throws -> DecodedSessionExport {
        let exporter = try DecodedSessionExporter(rootURL: wavRootURL)
        if let existing = exporter.existingExport(sessionID: archiveID) { return existing }
        let sessions = metadataSessions().sessions
        let current = sessions.first { (try? Self.archiveID(for: $0, ledger: ledger)) == archiveID }
        guard let session = current ?? encounterKey.flatMap({ key in
            sessions.first { Self.encounterKey(for: $0) == key }.flatMap { prefix(of: $0, matching: archiveID) }
        }) else {
            throw DecodedSessionExporterError.unknownSession(archiveID)
        }
        let full: PendantSessionManifest
        do { full = try fullSession(from: session) } catch let failure as PendantVaultSessionPageFailureError {
            PendantPageIndex.forget([failure.failure.identity], ledger: ledger)
            throw DecodedSessionExporterError.corruptExport(sessionID: archiveID)
        }
        return try exporter.export(full, sessionID: archiveID)
    }

    /// Archive IDs of every encounter whose audio can be made from the vault right now.
    public func rebuildableArchiveIDs() -> Set<String> {
        Set(metadataSessions().sessions.compactMap { try? Self.archiveID(for: $0, ledger: ledger) })
    }

    /// Deletes the pages of recordings the user deleted (`deletedKeys`), when every page of the encounter was received
    /// before `cutoff`. Silent pages are never removed here: nothing proves they hold no sound the app could not
    /// decode, and the Mac may be the only copy. Returns the number of pages removed.
    @discardableResult
    public func removePagesOfDeletedRecordings(deletedKeys: Set<String>, receivedBefore cutoff: Date) throws -> Int {
        var identities: [PendantPageIdentity] = []
        for session in metadataSessions().sessions {
            guard !deletedKeys.isDisjoint(with: Self.pageKeys(for: session)) else { continue }
            let settled = session.contributions.allSatisfy { ledger.record(for: $0.identity).map { $0.receivedAt < cutoff } ?? false }
            if settled { identities += session.contributions.map(\.identity) }
        }
        return identities.isEmpty ? 0 : try ledger.remove(identities)
    }

    /// The pages of an encounter worked out from facts, read for real: each raw file is read, checked against the
    /// ledger's hash and parsed, and its audio packets are taken. Fails with the page that cannot be used.
    private func fullSession(from session: PendantSessionManifest) throws -> PendantSessionManifest {
        PendantPageIndex.noteRawReads(session.contributions.count)
        var contributions: [PendantSessionPageContribution] = []
        for contribution in session.contributions {
            let identity = contribution.identity
            guard let record = ledger.record(for: identity), let rawPage = try? Data(contentsOf: ledger.rawPageURL(for: identity)) else {
                throw PendantVaultSessionPageFailureError(failure: .rawPageUnavailable(identity))
            }
            let actual = PendantPageLedger.sha256Hex(rawPage)
            guard actual == record.rawPageHash else {
                throw PendantVaultSessionPageFailureError(failure: .rawPageHashMismatch(identity, expected: record.rawPageHash, actual: actual))
            }
            let page: PendantSessionPage
            do { page = PendantSessionPage(identity: identity, summary: try parser.decode(rawPage)) } catch {
                throw PendantVaultSessionPageFailureError(failure: .parseFailed(identity, reason: String(describing: error)))
            }
            var ignored: [PendantSessionDiagnostic] = []
            contributions.append(PendantSessionPageContribution(
                identity: identity, timestamp: page.summary.timestamp,
                encodedOpusBytes: PendantSessionAssembler.keptPackets(in: page, diagnostics: &ignored)
            ))
        }
        return PendantSessionManifest(index: session.index, contributions: contributions, openingBoundary: session.openingBoundary, closingBoundary: session.closingBoundary)
    }

    private struct PendantVaultSessionPageFailureError: Error { let failure: PendantVaultSessionPageFailure }

    struct MetadataLoad {
        let sessions: [PendantSessionManifest]
        let failures: [PendantVaultSessionPageFailure]
        let diagnostics: [PendantSessionDiagnostic]
    }

    /// The encounters, from what is known about each page. Pages the index has not seen are read once. A page that
    /// failed, is gone, was changed or cannot be parsed is left out on its own, and reported.
    func metadataSessions() -> MetadataLoad {
        var failures: [PendantVaultSessionPageFailure] = []
        var candidates: [PendantPageRecord] = []
        for record in ledger.records {
            if record.state == .failed {
                var reason = "ledger record is failed"
                if case .failed(let value) = record.verification { reason = value }
                failures.append(.failedRecord(record.identity, reason: reason))
            } else {
                candidates.append(record)
            }
        }
        let facts = PendantPageIndex.facts(for: candidates, ledger: ledger, parser: parser)
        // A page that says it was recorded more than five minutes after the Mac received it has a clock that was set
        // ahead. Its time is left out, so it stays with the pages of its own burst and does not give the recording a
        // time of day; the page itself is kept.
        func trusted(_ record: PendantPageRecord, _ timestamp: UInt64?) -> UInt64? {
            guard let timestamp else { return nil }
            return timestamp > UInt64(Swift.max(0, record.receivedAt.timeIntervalSince1970 * 1_000)) + 300_000 ? nil : timestamp
        }
        var pages: [PendantSessionPage] = []
        for record in candidates {
            let identity = record.identity
            guard let known = facts[identity] else { failures.append(.rawPageUnavailable(identity)); continue }
            if let problem = known.problem {
                if problem.hasPrefix("hash:") {
                    failures.append(.rawPageHashMismatch(identity, expected: record.rawPageHash, actual: String(problem.dropFirst(5))))
                } else {
                    failures.append(.parseFailed(identity, reason: String(problem.dropFirst(6))))
                }
                continue
            }
            // Stand-in packets, one per kept packet: enough for the assembler to group and order the pages.
            var chunks = known.sampleCounts.enumerated().map { index, _ in
                FlashPageChunk(timeOffset: nil, audioData: placeholderAudio(start: index == 0 && known.didStart, stop: index == 0 && known.didStop, packet: true))
            }
            if chunks.isEmpty && (known.didStart || known.didStop) {
                chunks = [FlashPageChunk(timeOffset: nil, audioData: placeholderAudio(start: known.didStart, stop: known.didStop, packet: false))]
            }
            pages.append(PendantSessionPage(identity: identity, summary: FlashPageSummary(timestamp: trusted(record, known.timestamp), bootUptime: known.bootUptime, chunks: chunks)))
        }
        let assembly = assembler.assemble(pages)
        let counts = Dictionary(uniqueKeysWithValues: facts.map { ($0.key, $0.value.sampleCounts) })
        let sessions = assembly.sessions.map { session in
            PendantSessionManifest(
                index: session.index,
                contributions: session.contributions.map {
                    PendantSessionPageContribution(identity: $0.identity, timestamp: $0.timestamp, sampleCounts: counts[$0.identity] ?? [])
                },
                openingBoundary: session.openingBoundary,
                closingBoundary: session.closingBoundary
            )
        }
        return MetadataLoad(sessions: sessions, failures: failures, diagnostics: assembly.diagnostics)
    }

    private func placeholderAudio(start: Bool, stop: Bool, packet: Bool) -> FlashPageAudio {
        FlashPageAudio(
            pcmOmni: nil, pcmDirectional: nil, pcmBeamforming: nil,
            codecBeamforming: packet ? Data([0]) : nil, codecManualBeamforming: nil, pcmManualBeamforming: nil,
            didStartRecording: start ? true : nil, didStopRecording: stop ? true : nil, codecType: 1, numFrames: nil,
            degreeArrival: nil, hasEncryptedCodecPayload: false
        )
    }

    struct LoadedPages {
        let pages: [PendantSessionPage]
        let failures: [PendantVaultSessionPageFailure]
        let assembly: PendantSessionAssembly
    }

    func loadAndAssemble() -> LoadedPages {
        var loaded: [PendantSessionPage] = []
        var failures: [PendantVaultSessionPageFailure] = []

        for record in ledger.records {
            let identity = record.identity
            if record.state == .failed {
                let reason: String
                if case .failed(let value) = record.verification {
                    reason = value
                } else {
                    reason = "ledger record is failed"
                }
                failures.append(.failedRecord(identity, reason: reason))
                continue
            }

            let rawPage: Data
            do {
                rawPage = try Data(contentsOf: ledger.rawPageURL(for: identity))
            } catch {
                failures.append(.rawPageUnavailable(identity))
                continue
            }
            let actualHash = PendantPageLedger.sha256Hex(rawPage)
            guard actualHash == record.rawPageHash else {
                failures.append(.rawPageHashMismatch(identity, expected: record.rawPageHash, actual: actualHash))
                continue
            }
            do {
                loaded.append(PendantSessionPage(identity: identity, summary: try parser.decode(rawPage)))
            } catch {
                failures.append(.parseFailed(identity, reason: String(describing: error)))
            }
        }

        let assembly = assembler.assemble(loaded)
        return LoadedPages(pages: loaded, failures: failures, assembly: assembly)
    }

    /// A safe archive name derived from every source page identity and raw hash.
    /// A later sync that adds pages receives a different immutable archive ID.
    public static func archiveID(deviceID: String, sessionID: String, runID: String, manifestIndex: Int) -> String {
        let source = "\(deviceID)\u{1F}\(sessionID)\u{1F}\(runID)\u{1F}\(manifestIndex)"
        let hash = SHA256.hash(data: Data(source.utf8)).map { String(format: "%02x", $0) }.joined()
        return "pendant-\(hash.prefix(24))"
    }

    /// The key of the vault encounter whose first page was recorded at `date`: how a
    /// recording imported before encounter keys existed finds its pages.
    public func encounterKey(startingAt date: Date) -> String? {
        timestampSessions().first { session in
            guard let first = session.contributions.compactMap(\.timestamp).min() else { return false }
            return Date(timeIntervalSince1970: Double(first) / 1_000) == date
        }.map(Self.encounterKey(for:))
    }

    /// Permanently removes every vault page of one encounter. Only for an explicit,
    /// user-approved deletion; see `PendantPageLedger.remove`. Returns the pages removed.
    @discardableResult
    public func removePages(forEncounterKey key: String) throws -> Int {
        try removePages(forEncounterKeys: [key])
    }

    /// Removes the pages of every encounter that any of `keys` belongs to, working out the encounters once.
    @discardableResult
    public func removePages(forEncounterKeys keys: [String]) throws -> Int {
        let wanted = Set(keys)
        let identities = timestampSessions()
            .filter { !wanted.isDisjoint(with: Self.pageKeys(for: $0)) }
            .flatMap { $0.contributions.map(\.identity) }
        guard !identities.isEmpty else { return 0 }
        // A page that could not be used belongs to no encounter, so it would stay behind once the rest of its burst
        // is gone. Take it too, unless other usable pages of that burst remain.
        let removing = Set(identities)
        let all = ledger.records
        let stillUsable = Set(all.filter { !removing.contains($0.identity) && $0.state != .failed }.map { GroupKey($0.identity) })
        let leftovers = all.filter { record in
            !removing.contains(record.identity) && removing.contains { GroupKey($0) == GroupKey(record.identity) } && !stillUsable.contains(GroupKey(record.identity))
        }.map(\.identity)
        return try ledger.remove(identities + leftovers)
    }

    /// The encounters as the assembler cuts them, from what is known about each page. A page that failed, whose
    /// file is gone or that cannot be read is left out on its own; the rest of its burst stays.
    private func timestampSessions() -> [PendantSessionManifest] { metadataSessions().sessions }

    /// The key of the first page of the encounter that `key` belongs to, as the assembler cuts it now.
    /// A join is stored against this page, because it is the one that follows the cut.
    public func currentEncounterKey(for key: String) -> String? {
        timestampSessions().first(where: { Self.pageKeys(for: $0).contains(key) }).map(Self.encounterKey(for:))
    }

    /// Where each page's audio starts inside its encounter's audio, in seconds. The encounter's audio is
    /// its pages' Opus packets joined end to end, so an offset is the sum of the packet lengths before it.
    /// Pages with no audio are left out.
    public func pageAudioOffsets(forEncounterKey key: String) -> [PendantPageAudioOffset] {
        guard let session = metadataSessions().sessions.first(where: { Self.pageKeys(for: $0).contains(key) }) else { return [] }
        return Self.audioOffsets(of: session)
    }

    /// Every encounter in the vault with its page keys and its pages' audio offsets, from one load of the vault.
    public func allEncounterPageOffsets() -> [(pageKeys: Set<String>, offsets: [PendantPageAudioOffset])] {
        metadataSessions().sessions.map { (Self.pageKeys(for: $0), Self.audioOffsets(of: $0)) }
    }

    static func audioOffsets(of session: PendantSessionManifest) -> [PendantPageAudioOffset] {
        var samples = 0
        var offsets: [PendantPageAudioOffset] = []
        for contribution in session.contributions {
            let counts = contribution.sampleCounts
            guard !counts.isEmpty else { continue }
            offsets.append(PendantPageAudioOffset(
                pageKey: Self.pageKey(for: contribution.identity),
                startSeconds: Double(samples) / Double(OpusDecoder.sampleRate),
                timestampMilliseconds: contribution.timestamp
            ))
            samples += counts.reduce(0, +)
        }
        return offsets
    }

    /// Names one page. An encounter is recognised across syncs by any of its page keys, so
    /// pages that turn up later, even earlier ones, never make it look like a new encounter.
    static func pageKey(for identity: PendantPageIdentity) -> String { identity.stableKey }

    /// The key stored on a recording: its first page, as of the sync that imported it.
    static func encounterKey(for session: PendantSessionManifest) -> String {
        session.contributions.first.map { pageKey(for: $0.identity) } ?? "empty-\(session.index)"
    }

    static func pageKeys(for session: PendantSessionManifest) -> Set<String> {
        Set(session.contributions.map { pageKey(for: $0.identity) })
    }

    // A live pendant can append pages between import and transcription. Only rebuild the
    // exact prefix whose ordered identities and raw hashes match the original cache ID.
    private func prefix(of session: PendantSessionManifest, matching archiveID: String) -> PendantSessionManifest? {
        var digest = SHA256()
        for (index, page) in session.contributions.dropLast().enumerated() {
            guard let bytes = try? Self.archiveComponent(page.identity, first: index == 0, ledger: ledger) else { return nil }
            digest.update(data: bytes)
            if Self.archiveName(digest) == archiveID {
                return PendantSessionManifest(index: session.index, contributions: Array(session.contributions.prefix(index + 1)),
                                              openingBoundary: session.openingBoundary, closingBoundary: nil)
            }
        }
        return nil
    }

    private static func archiveComponent(_ identity: PendantPageIdentity, first: Bool, ledger: PendantPageLedger) throws -> Data {
        guard let record = ledger.record(for: identity) else { throw PendantPageLedgerError.missingPage(identity) }
        let fields = [identity.deviceID, identity.sessionID, identity.runID, String(identity.sequence), String(identity.pageIndex), record.rawPageHash]
        return Data(((first ? "" : "\u{1E}") + fields.joined(separator: "\u{1F}")).utf8)
    }

    private static func archiveName(_ digest: SHA256) -> String {
        "pendant-" + digest.finalize().prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    private static func archiveID(for session: PendantSessionManifest, ledger: PendantPageLedger) throws -> String {
        var digest = SHA256()
        for (index, page) in session.contributions.enumerated() {
            digest.update(data: try archiveComponent(page.identity, first: index == 0, ledger: ledger))
        }
        return archiveName(digest)
    }

    private struct GroupKey: Hashable {
        let deviceID: String
        let sessionID: String
        let runID: String

        init(_ identity: PendantPageIdentity) {
            deviceID = identity.deviceID
            sessionID = identity.sessionID
            runID = identity.runID
        }
    }
}
