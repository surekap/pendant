import Foundation

public struct PendantPageIngestion: Sendable {
    public let result: PendantPageIngestResult
    public let storageBuffer: PendantStorageBuffer
    public let summary: FlashPageSummary?
    /// The hash of the bytes that arrived. It differs from the record when a person released a clash.
    let arrivedHash: String
    var isReleasedClash: Bool {
        switch result { case .stored(let record), .duplicate(let record): record.rawPageHash != arrivedHash }
    }
}

public enum PendantPageIngestorError: Error, Equatable, Sendable {
    case valueOutOfRange(String)
    case deviceReportedPageError(UInt64)
}

/// Serializes raw storage-page ingestion. It preserves raw `FlashPage` bytes
/// first, then parses a bounded summary; parsing failure never removes a vault
/// copy and is reported as a failed verification state.
public actor PendantPageIngestor {
    private let ledger: PendantPageLedger
    private let parser: FlashPageParser
    private let errorLogURL: URL
    private let idStore: PendantIDStore?
    private var settledID: String?

    /// With `idStore` nil, the ID of a page is the connected one. Only tests do that, so it must be said.
    public init(rootURL: URL, parser: FlashPageParser? = nil, idStore: PendantIDStore?) throws {
        self.idStore = idStore
        self.errorLogURL = rootURL.appendingPathComponent("device-page-errors.log")
        self.ledger = try PendantPageLedger.shared(rootURL: rootURL)
        self.parser = try parser ?? FlashPageParser()
    }

    /// The ID that names the pages of the connected pendant. It is settled one time; a failure is tried again.
    public func pendantID(connected: String) throws -> String {
        guard let idStore else { return connected }
        if let settledID { return settledID }
        let id = try idStore.resolve(vaultIDs: ledger.deviceIDs, connected: connected)
        settledID = id
        return id
    }

    /// `deviceID` is the Bluetooth ID of the connected pendant. The page is stored under `pendantID(connected:)`, and not
    /// at all when that ID cannot be settled.
    public func ingest(_ pendantAllMessage: Data, deviceID: String, receivedAt: Date = Date()) throws -> PendantPageIngestion? {
        guard let buffer = try PendantStorageBufferParser.decode(from: pendantAllMessage) else { return nil }
        let identity = try makeIdentity(buffer, deviceID: pendantID(connected: deviceID))
        guard let flashPage = buffer.flashPage else {
            logDeviceError(identity, code: buffer.pageError ?? 0, at: receivedAt)
            throw PendantPageIngestorError.deviceReportedPageError(buffer.pageError ?? 0)
        }
        let hash = PendantPageLedger.sha256Hex(flashPage)
        let result = try ledger.ingest(flashPage, for: identity, receivedAt: receivedAt)
        if let pageError = buffer.pageError, pageError != 0 {
            try? ledger.markFailed(identity, reason: "Pendant reported flash page error \(pageError)")
            return PendantPageIngestion(result: result, storageBuffer: buffer, summary: nil, arrivedHash: hash)
        }
        do {
            let summary = try parser.decode(flashPage)
            return PendantPageIngestion(result: result, storageBuffer: buffer, summary: summary, arrivedHash: hash)
        } catch {
            // The immutable raw page remains available for a future decoder.
            try? ledger.markFailed(identity, reason: "Flash page parser rejected data")
            return PendantPageIngestion(result: result, storageBuffer: buffer, summary: nil, arrivedHash: hash)
        }
    }

    /// One line per page the pendant flagged as unreadable, so the pattern (which indices, how many) can be seen
    /// before deciding how a sync should treat them. Diagnostic only; a failure to write it is ignored.
    private func logDeviceError(_ identity: PendantPageIdentity, code: UInt64, at date: Date) {
        let line = Data("\(date.formatted(.iso8601)) index=\(identity.pageIndex) sequence=\(identity.sequence) session=\(identity.sessionID) run=\(identity.runID) error=\(code)\n".utf8)
        if let handle = try? FileHandle(forWritingTo: errorLogURL) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: line)
        } else {
            try? line.write(to: errorLogURL)
        }
    }

    /// Verify the bytes again off the UI thread. A page may have been deleted,
    /// replaced or marked bad since the live notification was processed.
    func verifyLivePages(_ records: [PendantPageRecord]) -> Bool {
        guard !records.isEmpty else { return false }
        for record in records {
            guard !Task.isCancelled, record.state != .failed,
                  let url = try? ledger.rawPageURL(for: record.identity),
                  let bytes = try? Data(contentsOf: url),
                  PendantPageLedger.sha256Hex(bytes) == record.rawPageHash else { return false }
        }
        return ledger.stillStored(records)
    }

    nonisolated func stillStored(_ records: [PendantPageRecord]) -> Bool {
        ledger.stillStored(records)
    }

    /// See `PendantPageLedger.hasConflictingPages`.
    nonisolated func hasConflictingPages() throws -> Bool { try ledger.hasConflictingPages() }

    /// See `PendantPageLedger.releaseConflictingPages`.
    func releaseConflictingPages() throws -> Int { try ledger.releaseConflictingPages() }

    /// The stored copy of a page that the pendant could not read this time, if there is one.
    func storedCopy(ofFlagged pendantAllMessage: Data, deviceID: String) -> PendantPageRecord? {
        guard let buffer = try? PendantStorageBufferParser.decode(from: pendantAllMessage),
              let identity = try? makeIdentity(buffer, deviceID: pendantID(connected: deviceID)),
              let record = ledger.recordToFree(for: identity), record.state != .failed,
              // A file that a power loss cut off can have a record with the hash of its beginning.
              let url = try? ledger.rawPageURL(for: identity), let bytes = try? Data(contentsOf: url), !bytes.isEmpty,
              (try? parser.decode(bytes)) != nil else { return nil }
        return record
    }

    nonisolated func holds(_ record: PendantPageRecord) -> Bool { ledger.holds(record) }

    /// The note that stops freeing is kept with the pages.
    nonisolated var freeingStop: FreeingStop { FreeingStop(folder: ledger.rootDirectory) }

    /// The first page that has no good file on the disk now. `pages` holds the pages of this read by index. Not on the
    /// actor and not on the main thread: it reads every file.
    nonisolated func firstBadPage(in range: ClosedRange<Int>, pages: [Int: PagesOfRead.Page]) async -> PageStop? {
        let ledger = ledger
        return await Task.detached(priority: .userInitiated) {
            for index in range {
                guard let page = pages[index] else {
                    return PageStop(index: index, reason: "the Pendant could not read this page, and there is no stored copy", isUnreadable: true)
                }
                let isGood = autoreleasepool {
                    ledger.hasGoodFile(page.record) && (page.arrivedHash == page.record.rawPageHash
                        || ledger.hasReleasedFile(page.record.identity, hash: page.arrivedHash))
                }
                guard page.record.identity.pageIndex == index, isGood else {
                    return PageStop(index: index, reason: "the stored file of this page is missing or damaged")
                }
            }
            return nil
        }.value
    }

    public func recordCount() -> Int { ledger.recordCount }

    /// Makes the pages stored so far durable (see `PendantPageLedger.flush`).
    /// Not on the actor and not on the main thread: pages that arrive meanwhile are still stored.
    nonisolated func flush() async throws {
        let ledger = ledger
        try await Task.detached(priority: .userInitiated) { try ledger.flush() }.value
    }
    public func records() -> [PendantPageRecord] { ledger.records }

    /// The pendant's messages are protobuf3, which leaves any field equal to 0 off the wire. So an
    /// absent identity field means 0, not "malformed": the first page of every burst has
    /// sequence 0 and carries no `seq` at all. Treating that as an error dropped those pages.
    private func makeIdentity(_ buffer: PendantStorageBuffer, deviceID: String) throws -> PendantPageIdentity {
        let session = try intValue(buffer.session, name: "session")
        let run = try intValue(buffer.run, name: "run")
        let sequence = try intValue(buffer.sequence, name: "sequence")
        let pageIndex = try intValue(buffer.pageIndex, name: "page index")
        return PendantPageIdentity(
            deviceID: deviceID,
            sessionID: String(session),
            runID: String(run),
            sequence: sequence,
            pageIndex: pageIndex
        )
    }

    private func intValue(_ value: UInt64?, name: String) throws -> Int {
        let value = value ?? 0
        guard value <= UInt64(Int.max) else { throw PendantPageIngestorError.valueOutOfRange(name) }
        return Int(value)
    }
}
