import Foundation
import PendantKit

/// The time of an event inside a line. The line itself has the time when it was written.
enum ClockText {
    static func of(_ date: Date, beside now: Date, in zone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let part = calendar.dateComponents([.month, .day, .hour, .minute, .second], from: date)
        let clock = String(format: "%02d:%02d:%02d", part.hour ?? 0, part.minute ?? 0, part.second ?? 0)
        return calendar.isDate(date, inSameDayAs: now) ? clock : String(format: "%02d-%02dT", part.month ?? 0, part.day ?? 0) + clock
    }
}

/// When the newest audio was recorded, and when its page arrived on the iPhone.
struct NewestAudio: Equatable {
    let recorded: Date, arrived: Date
}

/// Pages that arrive one after the other give one line in the log, at least every 5 minutes.
struct PageGroup {
    struct Page { let number: Int, date: Date }

    /// The app looks every 30 seconds, so a line comes at least every 5 minutes.
    static let quiet: TimeInterval = 60, longest: TimeInterval = 270
    var zone = TimeZone.current
    private var pages: [Page] = []
    private var audio: NewestAudio?
    private var began = Date.distantPast, ended = Date.distantPast

    init(zone: TimeZone = .current) { self.zone = zone }

    /// Gives the line of the group before, when these pages begin a new one.
    mutating func add(_ new: [Page], audio newAudio: NewestAudio?, at now: Date) -> String? {
        guard !new.isEmpty else { return nil }
        let line = isDue(at: now) ? finish(at: now) : nil
        if pages.isEmpty { began = now }
        pages += new
        ended = now
        if let newAudio, newAudio.recorded > audio?.recorded ?? .distantPast { audio = newAudio }
        return line
    }

    var isEmpty: Bool { pages.isEmpty }

    func isDue(at now: Date) -> Bool {
        !pages.isEmpty && (now.timeIntervalSince(ended) > Self.quiet || now.timeIntervalSince(began) >= Self.longest)
    }

    mutating func finish(at now: Date) -> String? {
        guard let from = pages.map(\.date).min(), let to = pages.map(\.date).max(),
              let first = pages.map(\.number).min(), let last = pages.map(\.number).max() else { return nil }
        defer { self = PageGroup(zone: zone) }
        func clock(_ date: Date) -> String { ClockText.of(date, beside: now, in: zone) }
        let age = audio.map { "newest-audio=\(clock($0.recorded)) audio-age=\(Int($0.arrived.timeIntervalSince($0.recorded)))s" } ?? "audio-age=unknown"
        return "pages new=\(pages.count) from=\(clock(from)) to=\(clock(to)) first=\(first) last=\(last) \(age)"
    }
}

/// A look at the list of all pages. It goes through the whole list, so it never runs on the main thread.
enum PageLook {
    struct Found: Sendable {
        let change: Int
        let new: [PendantPageRecord]
        let audio: NewestAudio?
    }

    static let pause: TimeInterval = 15
    /// So many of the newest pages are opened to find the newest audio.
    private static let opened = 50

    /// The seconds until the next look. The first packets after a quiet time are looked up soon.
    static func wait(last: Date?, at now: Date) -> TimeInterval {
        guard let last else { return 1 }
        return min(pause, max(1, pause - now.timeIntervalSince(last)))
    }

    /// Nil when nothing was stored since `change`. `known` is `UploadQueue.known`.
    static func look(_ ledger: PendantPageLedger, change: Int?, known: [PendantPageIdentity: String]) -> Found? {
        let now = ledger.changeCount
        guard now != change else { return nil }
        let new = ledger.records.filter { known[$0.identity] != $0.rawPageHash }
        return Found(change: now, new: new, audio: newestAudio(of: new, in: ledger))
    }

    /// Nil when no page says when it was recorded. A time before 2020 or in the future is a wrong clock.
    static func newestAudio(of records: [PendantPageRecord], in ledger: PendantPageLedger) -> NewestAudio? {
        let newest = records.sorted { $0.identity.pageIndex > $1.identity.pageIndex }.prefix(opened)
        return newest.compactMap { record -> NewestAudio? in
            guard let file = try? ledger.rawPageURL(for: record.identity), let data = try? Data(contentsOf: file),
                  let time = try? FlashPageParser().decode(data).timestamp else { return nil }
            let recorded = Date(timeIntervalSince1970: Double(time) / 1_000)
            guard recorded.timeIntervalSince1970 > 1_577_836_800, recorded < record.receivedAt.addingTimeInterval(300) else { return nil }
            return NewestAudio(recorded: recorded, arrived: record.receivedAt)
        }.max { $0.recorded < $1.recorded }
    }
}

/// All stored pages and the list of what the Mac has. With many pages this takes seconds, so it is made away from the main thread.
struct OpenedPages: Sendable {
    let ledger: PendantPageLedger
    let queue: UploadQueue
    let change: Int
    let newest: PendantPageRecord?
    /// Pages that the Bluetooth client stored before the app knew the ledger.
    let sinceStart: [PendantPageRecord]
    let audio: NewestAudio?

    init(vault: URL, confirmed: URL, since start: Date) throws {
        ledger = try PendantPageLedger.shared(rootURL: vault)
        var queue = try UploadQueue(file: confirmed)
        change = ledger.changeCount // before the records: a page that comes in between is seen by the next look
        let records = ledger.records
        queue.add(records)
        self.queue = queue
        newest = records.max { ($0.receivedAt, $0.identity.pageIndex) < ($1.receivedAt, $1.identity.pageIndex) }
        sinceStart = records.filter { $0.receivedAt >= start }
        audio = PageLook.newestAudio(of: sinceStart, in: ledger)
    }
}
