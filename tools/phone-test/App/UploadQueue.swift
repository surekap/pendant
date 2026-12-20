import Foundation
import PendantKit

/// What an answer from the Mac to one page means.
enum UploadAnswer: Equatable {
    case confirmed
    /// 401. Nothing is sent until the person gives another key.
    case wrongKey
    /// The Mac will not take this page: 409 is other content under this name. Sending it again gives the same answer.
    case refused(Int)
    case tryAgain

    init(status: Int, sameHash: Bool) {
        switch status {
        case 200: self = sameHash ? .confirmed : .tryAgain
        case 401: self = .wrongKey
        case 400, 409, 413, 422: self = .refused(status)
        default: self = .tryAgain
        }
    }
}

/// The pages that the Mac has not confirmed. What is stored comes from the page ledger. On the disk is only the list of
/// confirmed pages, one line for each, so a lost file only means that pages are sent again.
struct UploadQueue {
    private let file: URL
    /// Key of a page, and the hash that the Mac confirmed.
    private var confirmed: [String: String] = [:]
    private var pages: [String: PendantPageRecord] = [:]
    private var order: [String] = []
    /// The hash of each page that `add` saw.
    private(set) var known: [PendantPageIdentity: String] = [:]
    /// Refused since this start. They still count as waiting. The next start tries them one more time.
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

    /// Gives back the pages that were not known before, or have other content now. All records of the ledger may come
    /// every time: a page that is known costs one look.
    @discardableResult
    mutating func add(_ records: [PendantPageRecord]) -> [PendantPageRecord] {
        var new: [PendantPageRecord] = []
        for record in records where known[record.identity] != record.rawPageHash {
            known[record.identity] = record.rawPageHash
            new.append(record)
            let key = record.identity.stableKey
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

    /// `key` is `PendantPageIdentity.stableKey`. A page leaves the list only after a 200 with its own hash.
    @discardableResult
    mutating func answered(key: String, status: Int, sha256: String?) throws -> UploadAnswer {
        let page = pages[key]
        let answer = UploadAnswer(status: status, sameHash: page != nil && sha256?.lowercased() == page?.rawPageHash)
        switch answer {
        case .confirmed:
            guard let page else { break }
            try write(key, page.rawPageHash)
            confirmed[key] = page.rawPageHash
            pages[key] = nil
            refusedKeys.remove(key)
            if let place = order.firstIndex(of: key) { order.remove(at: place) }
        case .refused:
            if page != nil { refusedKeys.insert(key) }
        case .wrongKey, .tryAgain:
            break
        }
        return answer
    }

    /// The file of this page cannot be read now. Like a refused page, it waits for the next start.
    mutating func setAside(_ key: String) { if pages[key] != nil { refusedKeys.insert(key) } }

    func record(_ key: String) -> PendantPageRecord? { pages[key] }

    private mutating func write(_ key: String, _ hash: String) throws {
        if !FileManager.default.fileExists(atPath: file.path) { try Data().write(to: file) }
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("\(endsInsideALine ? "\n" : "")\(key) \(hash)\n".utf8))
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
