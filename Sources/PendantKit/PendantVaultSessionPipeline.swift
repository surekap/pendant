import Crypto
import Domain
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
    /// Every page that was looked at, also one without sound or one that cannot be read. Not the ones that wait.
    public let seenPages: [PendantPageIdentity]
    /// When pages that wait for missing ones before them may be imported. Nil when none wait.
    public let nextLook: Date?

    public init(
        loadedPageIdentities: [PendantPageIdentity],
        failedPages: [PendantVaultSessionPageFailure],
        diagnostics: [PendantSessionDiagnostic],
        exportedSessions: [PendantLibraryExportedSession],
        skippedEmptySessions: [PendantSkippedEmptySession],
        seenPages: [PendantPageIdentity] = [],
        nextLook: Date? = nil
    ) {
        self.seenPages = seenPages
        self.nextLook = nextLook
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
/// `removeDeletedPages`, for a deletion the user approved.
public struct PendantVaultSessionPipeline {
    private let ledger: PendantPageLedger
    private let parser: FlashPageParser
    private let assembler: PendantSessionAssembler
    private let deleted: DeletedEncounterRegistry?
    private let library: [LibraryRecording]
    private let checksOldFiles: Bool

    /// `assembler` carries the encounter gap: the silence after which the next page
    /// starts a new recording. `deleted` has the pages the user deleted; they are left out of every encounter, unless
    /// a recording in `library` (all recordings there are) holds them. With `checksOldFiles` false, the raw files of
    /// pages that are known already are not looked at again.
    public init(
        ledger: PendantPageLedger, parser: FlashPageParser, assembler: PendantSessionAssembler = PendantSessionAssembler(),
        deleted: DeletedEncounterRegistry? = nil, library: [LibraryRecording] = [], checksOldFiles: Bool = true
    ) throws {
        try deleted?.validateHistory()
        self.checksOldFiles = checksOldFiles
        self.ledger = ledger
        self.parser = parser
        self.assembler = assembler
        self.deleted = deleted
        self.library = library
    }

    public init(ledger: PendantPageLedger) throws {
        try self.init(ledger: ledger, parser: FlashPageParser())
    }

    public init(
        vaultRootURL: URL, assembler: PendantSessionAssembler = PendantSessionAssembler(),
        deleted: DeletedEncounterRegistry? = nil, library: [LibraryRecording] = [], checksOldFiles: Bool = true
    ) throws {
        try self.init(ledger: PendantPageLedger.shared(rootURL: vaultRootURL), parser: FlashPageParser(),
                  assembler: assembler, deleted: deleted, library: library, checksOldFiles: checksOldFiles)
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
    /// Pages the user deleted are left out, so they do not come back when the pendant sends them again.
    /// With `waitingAt` (the time now), pages after a missing page are left out for a while: see `LatePages`.
    public func describeForLibrary(waitingAt now: Date? = nil) -> PendantLibrarySyncReport {
        let load = metadataSessions(waitingAt: now)
        var exported: [PendantLibraryExportedSession] = []
        var skipped: [PendantSkippedEmptySession] = []
        var lostByBurst: [GroupKey: Int] = [:]
        for failure in load.failures { lostByBurst[GroupKey(failure.identity), default: 0] += 1 }

        for session in load.sessions {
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
            skippedEmptySessions: skipped,
            seenPages: load.seen,
            nextLook: load.nextLook
        )
    }

    /// The WAV of one encounter (named by `archiveID`, as `describeForLibrary` reports it), made from the vault's pages
    /// if it is not already below `wavRootURL`. A page that cannot be read now is forgotten, so the next sync reports it.
    @discardableResult
    public func exportEncounter(archiveID: String, wavRootURL: URL, encounterKey: String? = nil) throws -> DecodedSessionExport {
        let exporter = try DecodedSessionExporter(rootURL: wavRootURL)
        if let existing = exporter.existingExport(sessionID: archiveID) { return existing }
        let load = metadataSessions()
        let current = load.sessions.first { (try? Self.archiveID(for: $0, ledger: ledger)) == archiveID }
        // The pages of the recording's last import are found also when the encounter has grown, or is now a part of
        // another one (after a merge, or with a longer gap).
        guard let session = current ?? encounterKey.flatMap({ load.map.run(startingAt: $0, archiveID: archiveID) }).map({ pages in
            PendantSessionManifest(index: 0, contributions: pages.map {
                PendantSessionPageContribution(identity: $0.identity, timestamp: $0.timestamp, sampleCounts: [])
            }, openingBoundary: nil, closingBoundary: nil)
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

    /// Removes pages that the user deleted from the vault, and returns how many. A page is removed only if it is in the
    /// list of deleted pages and no recording in the library holds it, or may hold it. With `receivedBefore` only
    /// pages the Mac got before that time go. Silent pages that were not deleted are never removed: nothing proves
    /// they hold no sound the app could not decode, and the Mac may be the only copy.
    @discardableResult
    public func removeDeletedPages(receivedBefore cutoff: Date? = nil) throws -> Int {
        try deleted?.validateHistory()
        guard let deleted, !deleted.isEmpty else { return 0 }
        let candidates = ledger.records.filter { record in
            (cutoff.map { record.receivedAt < $0 } ?? true) && deleted.contains(record.identity, rawPageHash: record.rawPageHash)
        }.map(\.identity)
        guard !candidates.isEmpty else { return 0 }
        let holders = pageHolders(of: library)
        return try ledger.remove(candidates.filter { !holders.mayBeHeld($0) })
    }

    /// Who holds which page, for a delete.
    func pageHolders(of recordings: [LibraryRecording]) -> PageHolders { PageHolders(recordings, in: pageMap()) }
    func pageMap() -> VaultPageMap { metadataSessions().map }

    /// How the audio of `joined` fits the audio that `parts` had before the merge.
    public func fit(of joined: LibraryRecording, joining parts: [LibraryRecording]) -> JoinedAudio {
        let map = pageMap()
        var before: [VaultPage] = []
        for part in parts {
            guard let pages = map.pages(of: part).known else { return .unknown }
            before += pages
        }
        guard let after = map.pages(of: joined).known else { return .unknown }
        guard after.starts(with: before) else { return .different }
        let seconds = Double(before.reduce(0) { $0 + $1.samples }) / Double(OpusDecoder.sampleRate)
        return after.count == before.count ? .same(seconds: seconds) : .longer(transcribed: seconds)
    }

    /// Pages of recordings whose audio was deleted by an older version, which did not note the pages: they must not
    /// come back either. Pages that a recording with audio holds are left out. So is a page with the number of a page
    /// that is noted already: that one was the old audio, and this is new.
    public func unnotedPagesOfDeletedAudio() -> [DeletedPage] {
        let textOnly = library.filter { $0.mediaRelativePath == nil }
        guard textOnly.contains(where: { if case .pendant = $0.source { return true } else { return false } }) else { return [] }
        let map = pageMap()
        let pages = textOnly.flatMap(map.pagesOfDeletedAudio(of:)).filter { !(deleted?.notes($0.identity, key: $0.key) ?? false) }
        guard !pages.isEmpty else { return [] }
        let holders = PageHolders(library, in: map)
        return pages.filter { !holders.mayBeHeld($0.identity) }.map(\.deleted)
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
        /// Every usable page, also the deleted ones that are still in the vault.
        let map: VaultPageMap
        let seen: [PendantPageIdentity]
        let nextLook: Date?
    }

    var ledgerRecords: [PendantPageRecord] { ledger.records }

    /// The encounters, from what is known about each page. Pages the index has not seen are read once. A page that
    /// failed, is gone, was changed or cannot be parsed is left out on its own, and reported.
    func metadataSessions(waitingAt now: Date? = nil) -> MetadataLoad {
        var failures: [PendantVaultSessionPageFailure] = []
        var candidates: [PendantPageRecord] = []
        let records = ledger.records
        for record in records {
            if record.state == .failed {
                var reason = "ledger record is failed"
                if case .failed(let value) = record.verification { reason = value }
                failures.append(.failedRecord(record.identity, reason: reason))
            } else {
                candidates.append(record)
            }
        }
        let facts = PendantPageIndex.facts(for: candidates, ledger: ledger, parser: parser, checkingFiles: checksOldFiles)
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
        let counts = Dictionary(uniqueKeysWithValues: facts.map { ($0.key, $0.value.sampleCounts) })
        let hashes = Dictionary(uniqueKeysWithValues: candidates.map { ($0.identity, $0.rawPageHash) })
        let effective = Dictionary(grouping: pages, by: \.identity.deviceID).values
            .reduce(into: [PendantPageIdentity: UInt64]()) { $0.merge(PendantSessionAssembler.effectiveTimestamps($1)) { old, _ in old } }
        let registry = deleted
        let map = VaultPageMap(pages.map { page in
            VaultPage(identity: page.identity, key: page.identity.stableKey, rawPageHash: hashes[page.identity] ?? "",
                      timestamp: page.summary.timestamp, time: effective[page.identity],
                      samples: (counts[page.identity] ?? []).reduce(0, +))
        }, isDeleted: { registry?.contains($0.identity, rawPageHash: $0.rawPageHash, key: $0.key) ?? false })
        let left = deletedPages(in: map)
        var late: LatePages?
        if let now {
            var found = LatePages(records, deleted: Set(deleted?.pages.map(\.identity.pageIndex) ?? []), now: now)
            if !found.held.isEmpty {
                let holders = PageHolders(library, in: map)
                found.release(holders.mayBeHeld)
            }
            late = found
        }
        let waiting = late?.held ?? []
        let assembly = assembler.assemble(waiting.isEmpty ? pages : pages.filter { !waiting.contains($0.identity) },
                                          deleted: left.pages, notDeleted: left.numberUsedAgain)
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
        return MetadataLoad(sessions: sessions, failures: failures, diagnostics: assembly.diagnostics, map: map,
                            seen: records.map(\.identity).filter { !waiting.contains($0) }, nextLook: late?.until)
    }

    /// The pages to leave out: every deleted page, with its place in time. A page that a recording in the library
    /// certainly holds is not deleted, whatever the list says: the app can stop between noting the pages and
    /// deleting the recording.
    /// `numberUsedAgain` are pages in the vault whose number a deleted page had too: they hold other audio, and stay.
    private func deletedPages(in map: VaultPageMap) -> (pages: [DeletedPage], numberUsedAgain: Set<PendantPageIdentity>) {
        guard let deleted, !deleted.isEmpty else { return ([], []) }
        let here = map.devices.joined().filter { deleted.contains($0.identity, rawPageHash: $0.rawPageHash, key: $0.key) }
        let known = Set(here.map(\.identity))
        let holders = here.isEmpty ? nil : PageHolders(library, in: map)
        let gone = deleted.pages.filter { !known.contains($0.identity) }
        return (here.filter { !(holders?.isHeld($0.identity) ?? false) }.map(\.deleted) + gone,
                Set(map.devices.joined().map(\.identity)).intersection(gone.map(\.identity)))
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

    /// What each recording showed, if the vault still has an encounter of exactly those pages. Nil for a recording
    /// whose encounter is different now.
    public func shownAudio(of recordings: [LibraryRecording]) -> [ShownAudio?] {
        let sessions = Dictionary(metadataSessions().sessions.compactMap { session in
            (try? Self.archiveID(for: session, ledger: ledger)).map { ($0, session) }
        }, uniquingKeysWith: { first, _ in first })
        return recordings.map { VaultPageMap.archiveID(of: $0).flatMap { sessions[$0] }.map { ShownAudio($0) } }
    }

    /// What each recording showed, also when its encounter has grown at the end since. Every time in the audio that the
    /// user saw then still names the same page. Nil after any other change, also when the new pages are the audio of
    /// another recording in the library: then the two were joined, and a cut would divide the text of only one.
    public func stillShown(of recordings: [LibraryRecording]) -> [ShownAudio?] {
        let sessions = metadataSessions().sessions
        return recordings.map { recording in
            guard let wanted = VaultPageMap.archiveID(of: recording) else { return nil }
            for session in sessions {
                if let key = recording.pendantEncounterKey, key != Self.encounterKey(for: session) { continue }
                guard let count = pageCount(of: session, startingWith: wanted) else { continue }
                return joinsAnother(session.contributions.dropFirst(count), than: recording.id) ? nil : ShownAudio(session, count: count)
            }
            return nil
        }
    }

    /// How many of the first pages of this encounter give this archive ID. Nil when no number of them does.
    private func pageCount(of session: PendantSessionManifest, startingWith archiveID: String) -> Int? {
        var digest = SHA256()
        for (index, page) in session.contributions.enumerated() {
            guard let record = ledger.record(for: page.identity) else { return nil }
            digest.update(data: Self.archiveComponent(page.identity, rawPageHash: record.rawPageHash, first: index == 0))
            if Self.archiveName(digest) == archiveID { return index + 1 }
        }
        return nil
    }

    /// Another recording in the library starts in these pages.
    private func joinsAnother(_ pages: ArraySlice<PendantSessionPageContribution>, than id: UUID) -> Bool {
        guard !pages.isEmpty else { return false }
        let keys = Set(pages.map { Self.pageKey(for: $0.identity) })
        let times = Set(pages.compactMap(\.timestamp).map { Date(timeIntervalSince1970: Double($0) / 1_000) })
        return library.contains { other in
            guard other.id != id, other.mediaRelativePath != nil, case .pendant = other.source else { return false }
            // A recording from before keys existed starts at its first page with a time.
            return other.pendantEncounterKey.map(keys.contains) ?? times.contains(other.startedAt)
        }
    }

    /// The encounter that this page is in now.
    func encounter(containing key: String) -> ShownAudio? {
        metadataSessions().sessions.first { Self.pageKeys(for: $0).contains(key) }.map { ShownAudio($0) }
    }

    /// The pages of every encounter in the vault, in order.
    func encounterPages() -> [[PendantPageIdentity]] { metadataSessions().sessions.map { $0.contributions.map(\.identity) } }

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

    static func archiveComponent(_ identity: PendantPageIdentity, rawPageHash: String, first: Bool) -> Data {
        let fields = [identity.deviceID, identity.sessionID, identity.runID, String(identity.sequence), String(identity.pageIndex), rawPageHash]
        return Data(((first ? "" : "\u{1E}") + fields.joined(separator: "\u{1F}")).utf8)
    }

    private static func archiveName(_ digest: SHA256) -> String {
        "pendant-" + digest.finalize().prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    private static func archiveID(for session: PendantSessionManifest, ledger: PendantPageLedger) throws -> String {
        var digest = SHA256()
        for (index, page) in session.contributions.enumerated() {
            guard let record = ledger.record(for: page.identity) else { throw PendantPageLedgerError.missingPage(page.identity) }
            digest.update(data: archiveComponent(page.identity, rawPageHash: record.rawPageHash, first: index == 0))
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

/// The audio of a merged recording, compared with the audio its parts were transcribed from.
public enum JoinedAudio: Equatable, Sendable {
    /// Exactly the parts, one after another.
    case same(seconds: TimeInterval)
    /// The parts, and then pages that arrived since. The transcript is complete up to `transcribed`.
    case longer(transcribed: TimeInterval)
    /// Pages are there that no part had, before or between the others: all of it must be transcribed.
    case different
    /// The stored facts do not say it.
    case unknown
}
