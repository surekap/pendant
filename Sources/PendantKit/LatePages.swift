import Domain
import Foundation

/// The iPhone has several uploads open at the same time, so pages can arrive in another order than they were recorded.
/// An import between them would make two recordings of one conversation. So pages after a missing page index wait, but
/// not longer than `limit`: a page that never comes must not hold the others.
struct LatePages: Equatable {
    static let limit: TimeInterval = 30 * 60

    private(set) var held: Set<PendantPageIdentity> = []
    /// When the first of them may be imported without the missing ones.
    private(set) var until: Date?

    /// `deleted` are the indexes of pages that the user deleted: they are not missing.
    init(_ records: [PendantPageRecord], deleted: Set<Int> = [], now: Date, limit: TimeInterval = Self.limit) {
        func isNew(_ date: Date) -> Bool { abs(now.timeIntervalSince(date)) < limit }
        for records in Dictionary(grouping: records, by: \.identity.deviceID).values {
            let arrivals = Dictionary(records.map { ($0.identity.pageIndex, $0.receivedAt) }, uniquingKeysWith: min)
            var previous: Int?, start: Int?
            // The arrival of the first page after the last hole counts for all pages up to the next hole.
            var run: (start: Int, arrival: Date)?
            func close() {
                guard let found = run, isNew(found.arrival) else { return }
                start = min(start ?? found.start, found.start)
                let end = found.arrival.addingTimeInterval(limit)
                until = min(until ?? end, end)
            }
            for index in Set(arrivals.keys).union(deleted).sorted() {
                if let previous, previous + 1 != index { close(); run = (index, .distantFuture) }
                if let arrival = arrivals[index], let current = run { run = (current.start, min(current.arrival, arrival)) }
                previous = index
            }
            close()
            guard let start else { continue }
            held.formUnion(records.filter { $0.identity.pageIndex >= start && isNew($0.receivedAt) }.map(\.identity))
        }
    }

    /// Pages that a recording has already cannot wait: an import without them would make that recording shorter.
    mutating func release(_ isImported: (PendantPageIdentity) -> Bool) {
        held = held.filter { !isImported($0) }
        if held.isEmpty { until = nil }
    }
}

extension PendantVaultSessionPipeline {
    /// Which of these recordings exist only because pages before them came too late: all their pages are in the encounter
    /// `pageKeys` now, and a page before them arrived after the recording was made.
    func madeTooEarly(_ leftovers: [LibraryRecording], in pageKeys: Set<String>) -> Set<UUID> {
        let map = pageMap()
        let arrivals = Dictionary(ledgerRecords.map { ($0.identity, $0.receivedAt) }, uniquingKeysWith: { $1 })
        return Set(leftovers.filter { recording in
            guard let mine = map.pages(of: recording).known, let first = mine.first, mine.allSatisfy({ pageKeys.contains($0.key) }),
                  let device = map.devices.first(where: { $0.contains { $0.identity == first.identity } }) else { return false }
            return device.prefix { $0.identity != first.identity }.contains { page in
                pageKeys.contains(page.key) && arrivals[page.identity].map { $0 > recording.createdAt } == true
            }
        }.map(\.id))
    }
}

/// Removes the rows that an import made too early, when nobody changed them. Their audio and text are in the recording that
/// took the pages. A row that a person changed stays.
public struct LateLeftovers: Sendable {
    let store: LocalLibraryStore
    let log: PhoneChangeLog

    public init(store: LocalLibraryStore, log: PhoneChangeLog) { (self.store, self.log) = (store, log) }

    /// `leftovers` must be noted in `MergedRecordings` already: a change from the iPhone then still finds its way.
    public func remove(_ leftovers: [LibraryRecording], in session: PendantLibraryExportedSession, pages: PendantLibraryPages) async -> Set<UUID> {
        guard !leftovers.isEmpty else { return [] }
        let early = await Task.detached(priority: .utility) { (try? pages.pipeline().madeTooEarly(leftovers, in: session.pageKeys)) ?? [] }.value
        var removed: Set<UUID> = []
        for id in early {
            guard let seen = await store.recording(id: id), let title = await log.generatedTitleIfUntouched(id) else { continue }
            // Looked at again in the same step as the delete, so that an edit that is made meanwhile is not lost.
            let gone = try? await store.delete(id: id) { $0.updatedAt == seen.updatedAt && $0.isAsImported(generatedTitle: title) }
            if gone == true { removed.insert(id) }
        }
        return removed
    }
}
