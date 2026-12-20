import Foundation
import PendantKit

/// Made-up pages in a temporary folder. No real recording.
final class MadeUpPages {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PendantPhone-\(UUID().uuidString)", isDirectory: true)
    let ledger: PendantPageLedger

    init() throws { ledger = try PendantPageLedger(rootURL: folder.appendingPathComponent("vault", isDirectory: true)) }
    deinit { try? FileManager.default.removeItem(at: folder) }

    func file(_ name: String) -> URL { folder.appendingPathComponent(name) }

    @discardableResult
    func page(_ index: Int, bytes: String? = nil, at time: TimeInterval = 0) throws -> PendantPageRecord {
        try page(index, data: Data((bytes ?? "page \(index)").utf8), at: time)
    }

    func page(_ index: Int, data: Data, at time: TimeInterval) throws -> PendantPageRecord {
        let identity = PendantPageIdentity(deviceID: "test-pendant-id", sessionID: "1", runID: "2", sequence: index, pageIndex: index)
        switch try ledger.ingest(data, for: identity, receivedAt: Date(timeIntervalSince1970: time + Double(index))) {
        case .stored(let record), .duplicate(let record): return record
        }
    }

    func pages(_ range: Range<Int>) throws -> [PendantPageRecord] { try range.map { try page($0) } }
}

/// The name in the list of confirmed pages.
extension PendantPageRecord { var key: String { PageName.text(for: identity) } }
