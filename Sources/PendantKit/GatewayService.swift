import Domain
import Foundation

enum GatewayProblem: Error, Equatable {
    case badRequest(String)
    /// No token, a wrong one, or one that was removed.
    case unauthorized
    case scope(GatewayScope)
    case notFound
    case unknownCursor
    case unavailable
}

/// What the app knows about its devices now.
public struct GatewayContacts: Equatable, Sendable {
    /// Nil when the Mac does not know it, because the iPhone collects.
    public var pendantConnected: Bool?
    public var pendantContact: Date?
    public var phoneContact: Date?

    public init(pendantConnected: Bool? = nil, pendantContact: Date? = nil, phoneContact: Date? = nil) {
        (self.pendantConnected, self.pendantContact, self.phoneContact) = (pendantConnected, pendantContact, phoneContact)
    }
}

/// The library for other apps, without the network. Each answer comes from the library as it is at that moment: `look` finds
/// out in no time that nothing changed.
public actor GatewayService {
    static let ledgerName = "gateway-ledger.json"
    static let mostChanges = 500, longestWait = 60

    private struct Stamp: Equatable { let inode, size: Int?; let date: Date? }
    /// All that an item is made from.
    private struct Source: Equatable { let recording: LibraryRecording; let rests: Bool; let mergedFrom: [UUID]; let owner: OwnerProfile; let pendant: String? }

    private let root: URL
    private let clients: GatewayClients
    private let reads: GatewayReads
    private let makeAudio: @Sendable (UUID) async throws -> URL?
    private let ledgerFile: GuardedFile
    private var ledger = GatewayLedger()
    private var items: [UUID: (source: Source, item: GatewayItem)] = [:]
    private var seen: [Stamp]?
    /// When the next text can go out without any change in the library.
    private var nextLook = Date.distantFuture
    private var devices: [GatewayDevice] = []
    /// The newest waiting request of each client.
    private var waits: [UUID: UUID] = [:]

    /// `audio` gives the small copy of a recording, or nil when there is none.
    public init(root: URL, clients: GatewayClients, audio: @escaping @Sendable (UUID) async throws -> URL?) {
        (self.root, self.clients, makeAudio) = (root, clients, audio)
        reads = GatewayReads(root: root)
        var read = GatewayLedger()
        ledgerFile = GuardedFile(root.appendingPathComponent(Self.ledgerName)) { read = try JSONDecoder().decode(GatewayLedger.self, from: $0) }
        ledger = read
    }

    /// Compares the library with the rows. Throws, and changes nothing, when the library cannot be read.
    public func look(now: Date = Date()) throws {
        let stamps = stamps() // before the files are read, so that a change meanwhile shows at the next look
        guard stamps != seen || now >= nextLook else { return }
        do {
            guard let recordings = try LocalLibraryStore.readOnlyLibrary(in: root)?.recordings else { throw GatewayProblem.unavailable }
            let ends = LibraryExport.mergeEnds(recordings: recordings, merged: try MergedRecordings(root: root).entries)
            let owner = OwnerProfile.load(root: root), pendant = pendantDeviceID, library = Set(recordings.map(\.id))
            guard RecordingAccess(root: root).pendantHistoryAvailable else { throw GatewayProblem.unavailable }
            let hidden = MergedRecordings.privateIDs(marked: Set(recordings.filter(\.isPrivate).map(\.id)), ends: ends)
            let mergedFrom = Dictionary(grouping: ends.keys, by: { ends[$0]! })
            var new: [UUID: (source: Source, item: GatewayItem)] = [:], next = Date.distantFuture
            for recording in recordings where !hidden.contains(recording.id) && !(ends[recording.id].map(library.contains) ?? false) {
                let settles = GatewayItem.settles(recording)
                if settles > now { next = min(next, settles) }
                let source = Source(recording: recording, rests: settles <= now, mergedFrom: (mergedFrom[recording.id] ?? []).sorted { $0.uuidString < $1.uuidString }, owner: owner, pendant: pendant)
                if let old = items[recording.id], old.source == source { new[recording.id] = old; continue }
                new[recording.id] = (source, .make(recording, owner: owner, mergedFrom: source.mergedFrom, pendantDeviceID: pendant, macDeviceID: macDeviceID, now: now))
            }
            try save { $0.look(at: new.values.map(\.item).sorted { ($0.startedAt, $0.id.uuidString) < ($1.startedAt, $1.id.uuidString) }, ends: ends, now: now) }
            (items, seen, nextLook) = (new, stamps, next)
        } catch { throw GatewayProblem.unavailable }
    }

    /// The rows are on the disk before anybody hears of them.
    private func save(_ change: (inout GatewayLedger) -> Bool) throws {
        var new = ledger
        guard change(&new) else { return }
        try ledgerFile.write(JSONEncoder().encode(new))
        ledger = new
    }

    private func stamps() -> [Stamp] {
        ["library.json", MergedRecordings.fileName, OwnerProfile.fileName, PendantIDStore.fileName,
         DeletedEncounterRegistry.fileName, "conversation-boundaries.json"].map { name in
            let facts = try? FileManager.default.attributesOfItem(atPath: root.appendingPathComponent(name).path)
            return Stamp(inode: facts?[.systemFileNumber] as? Int, size: facts?[.size] as? Int, date: facts?[.modificationDate] as? Date)
        }
    }

    private static func deviceID(_ kind: String, _ id: String) -> String { "\(kind)-" + PendantPageLedger.sha256Hex(Data(id.utf8)).prefix(12) }
    private var pendantDeviceID: String? { (try? PendantIDStore(folder: root).saved()).map { Self.deviceID("pendant", $0) } }
    private var macDeviceID: String { Self.deviceID("mac", clients.libraryID.uuidString) }

    /// The app calls this now and then.
    public func note(_ contacts: GatewayContacts, now: Date = Date()) throws {
        var new = [GatewayDevice(id: macDeviceID, kind: "mac", name: "Mac", connected: true, lastContact: nil)]
        if let id = pendantDeviceID {
            new.append(GatewayDevice(id: id, kind: "pendant", name: "Pendant", connected: contacts.pendantConnected, lastContact: contacts.pendantContact))
        }
        if let contact = contacts.phoneContact {
            new.append(GatewayDevice(id: Self.deviceID("iphone", clients.libraryID.uuidString), kind: "iphone", name: "iPhone", connected: nil, lastContact: contact))
        }
        devices = new
        try save { $0.note(new, now: now) }
    }

    /// Which apps read this recording.
    public func readers(of id: UUID) async -> [GatewayReader] {
        // Without a reader there is nothing to compare: the owner may not even use the gateway.
        guard await reads.wasRead(id) else { return [] }
        try? look()
        return await reads.readers(of: id, ledger: ledger, clients: clients.all)
    }

    // MARK: - Requests

    /// The permission as it is now: the owner can remove an app while its request waits.
    private func allowed(_ id: UUID, _ scopes: GatewayScope...) throws -> GatewayClient {
        guard let client = clients.client(id) else { throw GatewayProblem.unauthorized }
        for scope in scopes where !client.scopes.contains(scope) { throw GatewayProblem.scope(scope) }
        return client
    }

    var libraryID: UUID { clients.libraryID }

    /// With `wait`, the answer comes when something changes, or after that many seconds.
    func changes(for id: UUID, since: String?, limit: Int, wait: Int) async throws -> GatewayPage {
        let cursor = try since.map { text in
            guard let cursor = GatewayCursor(text) else { throw GatewayProblem.unknownCursor }
            return cursor
        }
        func page() throws -> GatewayPage {
            let client = try allowed(id, .items)
            try look()
            do { return try ledger.page(after: cursor, limit: min(max(1, limit), Self.mostChanges), devices: client.scopes.contains(.devices)) } catch { throw GatewayProblem.unknownCursor }
        }
        var found = try page()
        // When this cannot be saved, the page of a recording says "not yet". That does no harm.
        try? await reads.came(cursor, client: allowed(id))
        guard wait > 0 else { return found }
        // An app that started again must not fill the places with its old requests.
        let mine = UUID(), end = ContinuousClock.now + .seconds(min(wait, Self.longestWait))
        waits[id] = mine
        defer { if waits[id] == mine { waits[id] = nil } }
        while found.changes.isEmpty, ContinuousClock.now < end, waits[id] == mine {
            try await Task.sleep(for: .seconds(1))
            found = try page()
        }
        return found
    }

    private func shared(_ id: UUID) throws -> (item: GatewayItem, row: GatewayLedger.Row) {
        try look()
        guard let item = items[id]?.item, let row = ledger.row(id) else { throw GatewayProblem.notFound }
        return (item, row)
    }

    func item(_ item: UUID, for id: UUID) async throws -> Data {
        _ = try shared(item)
        try await noteRead([item], by: allowed(id, .items))
        // Again: the owner can have marked it meanwhile.
        let client = try allowed(id, .items), found = try shared(item)
        return try found.item.json(scopes: client.scopes, revision: found.row.revision, changedAt: found.row.changedAt)
    }

    /// Making the copy can take minutes.
    func audio(_ item: UUID, for id: UUID) async throws -> URL {
        for _ in 0..<3 {
            _ = try allowed(id, .items, .media)
            guard try shared(item).item.hasAudio else { throw GatewayProblem.notFound }
            let before = sound(of: item)
            guard let url = try await makeAudio(item) else { throw GatewayProblem.notFound }
            try await noteRead([item], by: allowed(id, .items, .media))
            _ = try allowed(id, .items, .media)
            guard try shared(item).item.hasAudio else { throw GatewayProblem.notFound }
            // After a cut, this copy still has the sound of the part that is another recording now.
            if sound(of: item) == before { return url }
        }
        throw GatewayProblem.unavailable
    }

    private func sound(of item: UUID) -> String? { items[item]?.source.recording.mediaRelativePath }

    private func noteRead(_ ids: [UUID], by client: GatewayClient) async throws {
        do { try await reads.note(ids, by: client) } catch { throw GatewayProblem.unavailable }
    }

    func devices(for id: UUID) throws -> [GatewayDevice] {
        _ = try allowed(id, .devices)
        return devices
    }

    /// Nil for a notification. The tools are those of the helper for Claude and ChatGPT.
    func mcp(_ request: Data, for id: UUID) async throws -> Data? {
        for _ in 0..<5 {
            let client = try allowed(id, .items, .transcripts), before = stamps()
            try look()
            var server = MCPServer(tools: TranscriptTools(root: root.standardizedFileURL.resolvingSymlinksInPath(), access: .everything), isReady: true)
            guard let reply = server.respond(request) else { return nil }
            let output = (reply["result"] as? MCPObject)?["structuredContent"] as? MCPObject
            let found = [output].compactMap { $0 } + (output?["recordings"] as? [MCPObject] ?? [])
            try await noteRead(found.compactMap { ($0["recordingId"] as? String).flatMap(UUID.init) }, by: client)
            _ = try allowed(id, .items, .transcripts)
            // Something changed meanwhile, maybe a mark: once more.
            guard before == stamps() else { continue }
            return try JSONSerialization.data(withJSONObject: reply, options: [.sortedKeys, .withoutEscapingSlashes])
        }
        throw GatewayProblem.unavailable
    }
}
