import Foundation

public struct GatewayDevice: Codable, Equatable, Sendable {
    public let id: String
    /// `pendant`, `mac` or `iphone` now.
    public let kind: String
    public var name: String
    /// Nil when the Mac does not know it.
    public var connected: Bool?
    public var lastContact: Date?

    public init(id: String, kind: String, name: String, connected: Bool?, lastContact: Date?) {
        (self.id, self.kind, self.name, self.connected, self.lastContact) = (id, kind, name, connected, lastContact)
    }
}

/// The place of a client in the changes. It belongs to one row file.
struct GatewayCursor: Equatable, Sendable {
    let epoch: String
    let number: Int
    /// Only while a client reads its first list: the last number when the list began.
    var start: Int?

    init(epoch: String, number: Int, start: Int? = nil) { (self.epoch, self.number, self.start) = (epoch, number, start) }

    init?(_ text: String) {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        let numbers = parts.dropFirst().compactMap { Int($0) }
        guard let epoch = parts.first, !epoch.isEmpty, (2...3).contains(parts.count), numbers.count == parts.count - 1, numbers.allSatisfy({ $0 >= 0 }) else { return nil }
        self.init(epoch: String(epoch), number: numbers[0], start: numbers.count == 2 ? numbers[1] : nil)
    }

    var text: String { "\(epoch).\(number)" + (start.map { ".\($0)" } ?? "") }
}

enum GatewayChangeType: String, Codable, Sendable {
    case itemStored = "item.stored", itemTranscribed = "item.transcribed", itemUpdated = "item.updated", itemMerged = "item.merged", itemRemoved = "item.removed"
    case deviceConnected = "device.connected", deviceDisconnected = "device.disconnected", deviceUpdated = "device.updated"
}

struct GatewayChange: Encodable, Equatable, Sendable {
    let type: GatewayChangeType
    let id: String
    var revision: Int64?
    var into: UUID?
    let changedAt: Date
}

struct GatewayPage: Equatable, Sendable {
    let changes: [GatewayChange]
    let cursor: GatewayCursor
    let more: Bool
}

/// One row for each item that went out at least one time, and for each device. It has no text. A client gets the last state
/// of each row that changed after its cursor, so nothing expires and no other code must report a change: `look` compares
/// the library with the rows.
struct GatewayLedger: Codable, Equatable, Sendable {
    enum Problem: Error { case unknownCursor }
    enum State: String, Codable, Sendable { case live, merged, removed }

    struct Row: Codable, Equatable, Sendable {
        var state: State
        var type: GatewayChangeType
        /// The place of the last change among all changes.
        var number: Int
        var revision: Int64
        var changedAt: Date
        var digest: String
        var textHash: String?
        /// Only of a merged one.
        var into: UUID?
    }

    struct DeviceRow: Codable, Equatable, Sendable {
        /// As of the last change.
        var device: GatewayDevice
        var type: GatewayChangeType
        var number: Int
        var changedAt: Date
    }

    static let contactPause: TimeInterval = 600

    private(set) var version = 1
    private(set) var epoch = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12))
    private(set) var number = 0
    private var rows: [UUID: Row] = [:]
    private var devices: [String: DeviceRow] = [:]

    func row(_ id: UUID) -> Row? { rows[id] }

    /// `items` are all items that are shared now, and `ends` says where the content of a merged recording is now.
    /// True when something changed.
    mutating func look(at items: [GatewayItem], ends: [UUID: UUID], now: Date) -> Bool {
        let before = number
        let shared = Set(items.map(\.id))
        for item in items {
            let old = rows[item.id]
            guard old?.state != .live || old?.digest != item.digest else { continue }
            let isNew = item.textHash != nil && (old?.state != .live || old?.textHash != item.textHash)
            change(item.id, to: .live, isNew ? .itemTranscribed : item.state == .processing ? .itemStored : .itemUpdated, now)
            rows[item.id]?.digest = item.digest
            rows[item.id]?.textHash = item.textHash
        }
        for (id, row) in rows.sorted(by: { $0.value.number < $1.value.number }) where row.state != .removed && !shared.contains(id) {
            if let end = ends[id], shared.contains(end) {
                if row.state != .merged || row.into != end { change(id, to: .merged, .itemMerged, into: end, now) }
            } else {
                change(id, to: .removed, .itemRemoved, now)
            }
        }
        return number != before
    }

    private mutating func change(_ id: UUID, to state: State, _ type: GatewayChangeType, into: UUID? = nil, _ now: Date) {
        number += 1
        let revision = max(Int64(now.timeIntervalSince1970 * 1_000), (rows[id]?.revision ?? 0) + 1)
        rows[id] = Row(state: state, type: type, number: number, revision: revision, changedAt: now, digest: "", into: into)
    }

    /// `devices` are all devices as they are now. True when something changed.
    mutating func note(_ devices: [GatewayDevice], now: Date) -> Bool {
        let before = number
        for device in devices {
            let old = self.devices[device.id]
            let type: GatewayChangeType
            if device.connected != old?.device.connected {
                type = device.connected.map { $0 ? .deviceConnected : .deviceDisconnected } ?? .deviceUpdated
            } else if let old {
                var same = old.device
                same.lastContact = device.lastContact
                let pauses = abs(now.timeIntervalSince(old.changedAt)) < Self.contactPause
                guard same != device || (device.lastContact != old.device.lastContact && !pauses) else { continue }
                type = .deviceUpdated
            } else {
                type = .deviceUpdated
            }
            number += 1
            self.devices[device.id] = DeviceRow(device: device, type: type, number: number, changedAt: now)
        }
        return number != before
    }

    /// The changes after `cursor`, oldest first. Without a cursor: all live items. A removal that comes while a client reads
    /// that first list is in it, because the client can have the item already.
    func page(after cursor: GatewayCursor?, limit: Int, devices withDevices: Bool) throws -> GatewayPage {
        if let cursor, cursor.epoch != epoch || cursor.number > number || cursor.start ?? 0 > number { throw Problem.unknownCursor }
        let start = cursor == nil ? number : cursor?.start, after = cursor?.number ?? 0
        var found: [(number: Int, change: GatewayChange)] = rows.compactMap { id, row in
            guard row.number > after, row.state == .live || row.number > start ?? 0 else { return nil }
            return (row.number, GatewayChange(type: row.type, id: id.uuidString, revision: row.revision, into: row.into, changedAt: row.changedAt))
        }
        if withDevices {
            found += devices.values.filter { $0.number > after }.map { ($0.number, GatewayChange(type: $0.type, id: $0.device.id, changedAt: $0.changedAt)) }
        }
        found.sort { $0.number < $1.number }
        let part = found.prefix(max(1, limit)), more = part.count < found.count
        let next = more ? GatewayCursor(epoch: epoch, number: part.last?.number ?? after, start: start) : GatewayCursor(epoch: epoch, number: number)
        return GatewayPage(changes: part.map(\.change), cursor: next, more: more)
    }
}
