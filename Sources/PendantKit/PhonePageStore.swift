import Domain
import Foundation

/// Stores the pages that the iPhone sends, in the same vault and with the same checks as pages from the Bluetooth client.
public actor PhonePageStore {
    private let ledger: PendantPageLedger
    private let parser: FlashPageParser
    private let idStore: PendantIDStore
    private var settledID: String?

    public init(libraryFolder: URL) throws {
        try self.init(ledger: .shared(rootURL: libraryFolder.appendingPathComponent("RawPageVault", isDirectory: true)), libraryFolder: libraryFolder)
    }

    init(ledger: PendantPageLedger, libraryFolder: URL) throws {
        self.ledger = ledger
        parser = try FlashPageParser()
        idStore = PendantIDStore(folder: libraryFolder)
    }

    /// The ID in the names of all pages. A library that never had a page gets a new one, and keeps it.
    public func pendantID() throws -> String {
        if let settledID { return settledID }
        let id = try idStore.resolve(vaultIDs: ledger.deviceIDs, connected: UUID().uuidString)
        settledID = id
        return id
    }

    public struct Result: Equatable, Sendable {
        public var answer: PagesAnswer
        /// Pages that the Mac did not have before.
        public var newPages: Int
    }

    /// Throws for a bundle that is not whole, and then stores nothing. A page gets its hash in the answer only after it is
    /// on the disk itself and was read back from there.
    public func store(_ bundle: Data, receivedAt: Date = Date()) throws -> Result {
        let pages = try PageBundle.decode(bundle)
        let pendantID = try pendantID()
        var newPages = 0
        var answers: [PageAnswer] = []
        var stored: [(place: Int, identity: PendantPageIdentity, hash: String)] = []
        for page in pages {
            guard let identity = PageName.identity(page.name, pendantID: pendantID) else {
                answers.append(PageAnswer(name: page.name, problem: PageAnswer.Problem.badName)); continue
            }
            guard page.sha256Matches else {
                answers.append(PageAnswer(name: page.name, problem: PageAnswer.Problem.badHash)); continue
            }
            // Until the disk has it, the answer is that it is not stored.
            answers.append(PageAnswer(name: page.name, problem: PageAnswer.Problem.notStored))
            do {
                if case .stored = try ledger.ingest(page.data, for: identity, receivedAt: receivedAt) { newPages += 1 }
                if (try? parser.decode(page.data)) == nil {
                    // The page stays, for a later version that can read it.
                    try? ledger.markFailed(identity, reason: "Flash page parser rejected data")
                }
                stored.append((answers.count - 1, identity, page.sha256.lowercased()))
            } catch PendantPageLedgerError.payloadCollision {
                answers[answers.count - 1].problem = PageAnswer.Problem.conflict
            } catch {}
        }
        // Without this nobody may say that a page is safe: the iPhone can tell the Pendant to delete it.
        if !stored.isEmpty, (try? ledger.flush()) != nil {
            for (place, identity, hash) in stored {
                guard let url = try? ledger.rawPageURL(for: identity), let bytes = try? Data(contentsOf: url),
                      PendantPageLedger.sha256Hex(bytes) == hash else { continue }
                answers[place] = PageAnswer(name: answers[place].name, sha256: hash)
            }
        }
        return Result(answer: PagesAnswer(pages: answers), newPages: newPages)
    }

    /// Everything that is in the vault now or was deleted from it. Ask before an import, and save it after the import worked.
    public func highestPages(deleted: DeletedEncounterRegistry) -> ImportedPages {
        ImportedPages(ledger.records.map(\.identity) + deleted.pages.map(\.identity))
    }
}

/// The highest page index of each "<session>/<run>" that an import has seen (`phone-imported-pages.json`). It only grows, so
/// that a deleted recording does not appear on the iPhone again as one that the Mac has not imported yet.
public struct ImportedPages: Equatable, Sendable {
    public static let fileName = "phone-imported-pages.json"
    public private(set) var highest: [String: Int] = [:]

    public init() {}

    init(_ identities: [PendantPageIdentity]) {
        for page in identities { highest["\(page.sessionID)/\(page.runID)", default: 0] = max(highest["\(page.sessionID)/\(page.runID)"] ?? 0, page.pageIndex) }
    }

    /// A file that cannot be read counts as empty: the next import fills it again.
    public init(folder: URL) {
        highest = (try? JSONDecoder().decode([String: Int].self, from: Data(contentsOf: folder.appendingPathComponent(Self.fileName)))) ?? [:]
    }

    public mutating func add(_ other: ImportedPages) { highest.merge(other.highest, uniquingKeysWith: max) }

    public func save(in folder: URL) throws {
        try PhoneLink.encoder.encode(highest).write(to: folder.appendingPathComponent(Self.fileName), options: .atomic)
    }
}

/// The library as the iPhone gets it.
public enum PhoneSnapshot {
    public enum Problem: Error { case libraryIsMissing }

    /// Nil when `known` is the revision of the library as it is now. Throws when the library cannot be read, and also when its
    /// file is gone while the iPhone has a library: an error must never look like an empty library.
    public static func make(root: URL, imported: ImportedPages, known: String?) throws -> LibrarySnapshot? {
        let library = try LocalLibraryStore.readOnlyLibrary(in: root)
        // The file itself, not the decoded values: a set has another order at each launch.
        let source = try (library?.bytes ?? Data()) + PhoneLink.encoder.encode(imported.highest)
        let revision = "\"\(PhoneLink.version)-\(PendantPageLedger.sha256Hex(source).prefix(32))\""
        if known == revision { return nil }
        guard let library else {
            guard known == nil else { throw Problem.libraryIsMissing }
            return LibrarySnapshot(revision: revision, recordings: [], importedPages: imported.highest)
        }
        let recordings = library.recordings.map { recording in
            var recording = recording
            recording.speakerPrints = [:]
            return recording
        }
        return LibrarySnapshot(revision: revision, recordings: recordings, importedPages: imported.highest)
    }
}
