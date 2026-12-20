import Foundation
import PendantKit

/// The pages that the Mac has not confirmed. What is stored comes from the page ledger. On the disk is only the list of
/// confirmed pages, one line for each, so a lost file only means that pages are sent again.
struct UploadQueue {
    private let file: URL
    /// Name of a page (`PageName`), and the hash that the Mac confirmed. There is only one Pendant ID.
    private var confirmed: [String: String] = [:]
    private var pages: [String: PendantPageRecord] = [:]
    private var order: [String] = []
    /// The hash of each page that `add` saw.
    private(set) var known: [PendantPageIdentity: String] = [:]
    /// Refused, or not readable. They still count as waiting, and are tried again after `forgetRefusals`.
    private var refusedKeys: Set<String> = []
    private var endsInsideALine = false

    init(file: URL) throws {
        self.file = file
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        let data = try Data(contentsOf: file)
        endsInsideALine = data.last.map { $0 != UInt8(ascii: "\n") } ?? false
        for line in data.split(separator: UInt8(ascii: "\n")) {
            let parts = String(decoding: line, as: UTF8.self).split(separator: " ")
            if parts.count == 2, parts[1].count == 64 { confirmed[String(parts[0])] = String(parts[1]) }
        }
    }

    var waiting: Int { pages.count }
    var refused: Int { refusedKeys.count }
    /// When the page that waits longest came. The list is in the order of arrival.
    var oldestWaiting: Date? { order.first.flatMap { pages[$0]?.receivedAt } }

    /// The hash that the Mac gave for this page.
    func confirmedHash(_ identity: PendantPageIdentity) -> String? { confirmed[PageName.text(for: identity)] }

    /// Gives back the pages that were not known before, or have other content now. All records of the ledger may come
    /// every time: a page that is known costs one look.
    @discardableResult
    mutating func add(_ records: [PendantPageRecord]) -> [PendantPageRecord] {
        var new: [PendantPageRecord] = []
        for record in records where known[record.identity] != record.rawPageHash {
            known[record.identity] = record.rawPageHash
            new.append(record)
            let key = PageName.text(for: record.identity)
            refusedKeys.remove(key)
            guard confirmed[key] != record.rawPageHash else { continue }
            if pages.updateValue(record, forKey: key) == nil { order.append(key) }
        }
        return new
    }

    /// The oldest pages that are not on their way and were not refused.
    func next(limit: Int, inFlight: Set<String>) -> [PendantPageRecord] {
        guard limit > 0 else { return [] }
        return Array(order.lazy.filter { !inFlight.contains($0) && !refusedKeys.contains($0) }.compactMap { pages[$0] }.prefix(limit))
    }

    func record(_ key: String) -> PendantPageRecord? { pages[key] }

    /// A page leaves the list only when the Mac gave the hash of the bytes that are stored here now. Gives back the keys
    /// that were confirmed. If the list cannot be written, nothing is confirmed.
    @discardableResult
    mutating func confirm(_ answers: [String: String]) throws -> Set<String> {
        let good = answers.filter { pages[$0.key]?.rawPageHash == $0.value.lowercased() }
        guard !good.isEmpty else { return [] }
        try write(good.map { ($0.key, $0.value.lowercased()) })
        let keys = Set(good.keys)
        for key in keys {
            confirmed[key] = pages[key]?.rawPageHash
            pages[key] = nil
            refusedKeys.remove(key)
        }
        order.removeAll(where: keys.contains)
        return keys
    }

    /// The Mac will not take this page, or its file cannot be read now.
    mutating func setAside(_ key: String) { if pages[key] != nil { refusedKeys.insert(key) } }
    /// Tries the pages again that were set aside.
    mutating func forgetRefusals() { refusedKeys = [] }

    private mutating func write(_ lines: [(key: String, hash: String)]) throws {
        if !FileManager.default.fileExists(atPath: file.path) { try Data().write(to: file) }
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        let text = (endsInsideALine ? "\n" : "") + lines.map { "\($0.key) \($0.hash)\n" }.joined()
        endsInsideALine = true // until all of it was written
        try handle.write(contentsOf: Data(text.utf8))
        endsInsideALine = false
    }
}

/// The pause after network errors. It grows, and the errors of one group of uploads count as one.
struct RetryPause {
    static let steps: [TimeInterval] = [30, 60, 120, 300, 900, 1_800]
    private var failures = 0
    private(set) var until: Date?

    func isOver(at now: Date) -> Bool { until.map { now >= $0 } ?? true }

    mutating func failed(at now: Date) {
        guard isOver(at: now) else { return }
        until = now.addingTimeInterval(Self.steps[min(failures, Self.steps.count - 1)])
        failures += 1
    }

    mutating func reset() { self = RetryPause() }
}
