import Foundation

/// An app that read an item.
public struct GatewayReader: Equatable, Sendable {
    /// Did the app get the request to remove its copy?
    public enum Request: Sendable { case got, notYet, cannot }
    public let name: String
    public let at: Date
    /// Says something only while the item is not shared.
    public let request: Request
}

/// Which app read which item and when, in `gateway-reads.json`. It has no text.
actor GatewayReads {
    static let fileName = "gateway-reads.json"

    private struct Client: Codable {
        var name: String
        var items: [UUID: Date] = [:]
        /// It asked for changes at least one time, so it can get a removal.
        var asks = false
        /// The last cursor that it sent. It has every change up to there.
        var cursor: String?
    }

    private struct File: Codable {
        var version = 1
        var clients: [UUID: Client] = [:]
    }

    private let guarded: GuardedFile
    private var file = File()

    init(root: URL) {
        var read = File()
        guarded = GuardedFile(root.appendingPathComponent(Self.fileName)) { read = try JSONDecoder().decode(File.self, from: $0) }
        file = read
    }

    /// Called before the answer goes out.
    func note(_ ids: [UUID], by client: GatewayClient, at now: Date = Date()) throws {
        guard !ids.isEmpty else { return }
        try change(client) { for id in ids { $0.items[id] = now } }
    }

    /// The client asked for the changes after `cursor`. Nil: from the start.
    func came(_ cursor: GatewayCursor?, client: GatewayClient) throws {
        let known = file.clients[client.id], text = cursor?.text ?? known?.cursor
        guard known?.asks != true || known?.cursor != text else { return }
        try change(client) { ($0.asks, $0.cursor) = (true, text) }
    }

    private func change(_ client: GatewayClient, _ body: (inout Client) -> Void) throws {
        var new = file
        var entry = new.clients[client.id] ?? Client(name: client.name)
        body(&entry)
        new.clients[client.id] = entry
        try guarded.write(JSONEncoder().encode(new))
        file = new
    }

    func wasRead(_ id: UUID) -> Bool { file.clients.values.contains { $0.items[id] != nil } }

    /// Also an app that the owner removed: it can still have its copy.
    func readers(of id: UUID, ledger: GatewayLedger, clients: [GatewayClient]) -> [GatewayReader] {
        file.clients.compactMap { key, client in
            guard let at = client.items[id] else { return nil }
            let request: GatewayReader.Request
            if !client.asks || !clients.contains(where: { $0.id == key }) {
                request = .cannot
            } else if let cursor = client.cursor.flatMap(GatewayCursor.init), cursor.epoch == ledger.epoch {
                // Without a row, the item is not in the list that the client read from the start. It removes its copy at the end.
                request = ledger.row(id).map { $0.number <= cursor.number } ?? (cursor.start == nil) ? .got : .notYet
            } else {
                request = .notYet
            }
            return GatewayReader(name: client.name, at: at, request: request)
        }.sorted { ($0.at, $0.name) < ($1.at, $1.name) }
    }
}
