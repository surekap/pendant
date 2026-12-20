import Foundation

/// Uploads that were given to iOS at about the same time, with the app on the screen or not. iOS may start uploads that
/// were made in the background much later, so the log must show how long each group took.
struct UploadGroup: Hashable {
    let created: Date
    let inBackground: Bool

    /// Whole seconds, because the time is kept in the name of each upload.
    init(created: Date, inBackground: Bool) {
        self.created = Date(timeIntervalSince1970: created.timeIntervalSince1970.rounded(.down))
        self.inBackground = inBackground
    }
}

/// The name of one upload. iOS keeps it also while the app does not run.
struct UploadName: Equatable {
    let key: String
    /// Nil for an upload of an older version of the app.
    let group: UploadGroup?

    init(key: String, group: UploadGroup?) { (self.key, self.group) = (key, group) }

    init(text: String) {
        let parts = text.split(separator: " ")
        guard parts.count == 3, let created = TimeInterval(parts[1]) else { self.init(key: text, group: nil); return }
        self.init(key: String(parts[0]), group: UploadGroup(created: Date(timeIntervalSince1970: created), inBackground: parts[2] == "b"))
    }

    var text: String { group.map { "\(key) \(Int($0.created.timeIntervalSince1970)) \($0.inBackground ? "b" : "f")" } ?? key }
}

extension UploadGroup {
    func text(beside now: Date, in zone: TimeZone) -> String {
        "created=\(ClockText.of(created, beside: now, in: zone)) app=\(inBackground ? "background" : "foreground")"
    }
}

/// The groups that are with iOS.
struct UploadGroups {
    static let longest: TimeInterval = 60
    private let zone: TimeZone
    private var counts: [UploadGroup: Int] = [:]
    private var made: [UploadGroup: Int] = [:]
    private var current: UploadGroup?

    init(zone: TimeZone = .current) { self.zone = zone }

    func open(_ group: UploadGroup) -> Int { counts[group] ?? 0 }

    /// The group for an upload that is made now.
    mutating func group(at now: Date, inBackground: Bool) -> UploadGroup {
        if let current, current.inBackground == inBackground, (0...Self.longest).contains(now.timeIntervalSince(current.created)) { return current }
        let new = UploadGroup(created: now, inBackground: inBackground)
        current = new
        return new
    }

    mutating func handedOver(_ group: UploadGroup) {
        counts[group, default: 0] += 1
        made[group, default: 0] += 1
    }

    /// An upload of the run before.
    mutating func found(_ group: UploadGroup?) { if let group { counts[group, default: 0] += 1 } }

    mutating func ended(_ group: UploadGroup?) {
        guard let group, let count = counts[group] else { return }
        counts[group] = count > 1 ? count - 1 : nil
    }

    func isDue(at now: Date) -> Bool { made.keys.contains { now.timeIntervalSince($0.created) > Self.longest } }

    /// What was given to iOS since the last lines.
    mutating func lines(at now: Date) -> [String] {
        defer { made = [:] }
        return made.sorted { $0.key.created < $1.key.created }.map { "uploads handed-over=\($0.value) \($0.key.text(beside: now, in: zone))" }
    }
}

/// The answers to many uploads give one line for each group: how many of each kind, when the first and the last came, and
/// the first and last page number of them.
struct UploadTally {
    private struct Part {
        var kinds: [String: Int] = [:]
        var first = Int.max, last = Int.min
        var from: Date, to: Date
    }
    /// The app looks every 30 seconds, so a line comes at least every 5 minutes.
    static let quiet: TimeInterval = 60, longest: TimeInterval = 270
    private let zone: TimeZone
    private var parts: [UploadGroup?: Part] = [:]
    private var began = Date.distantPast, ended = Date.distantPast

    init(zone: TimeZone = .current) { self.zone = zone }

    mutating func note(_ kind: String, page: Int, group: UploadGroup?, at now: Date) {
        if parts.isEmpty { began = now }
        ended = now
        var part = parts[group] ?? Part(from: now, to: now)
        part.kinds[kind, default: 0] += 1
        (part.first, part.last, part.to) = (min(part.first, page), max(part.last, page), now)
        parts[group] = part
    }

    func isDue(at now: Date) -> Bool {
        !parts.isEmpty && (now.timeIntervalSince(ended) > Self.quiet || now.timeIntervalSince(began) >= Self.longest)
    }

    /// `open`: how many uploads of a group are still with iOS.
    mutating func finish(at now: Date, open: (UploadGroup) -> Int) -> [String] {
        defer { self = UploadTally(zone: zone) }
        return parts.sorted { $0.value.from < $1.value.from }.map { group, part in
            let kinds = part.kinds.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
            let line = "uploads \(kinds) from=\(ClockText.of(part.from, beside: now, in: zone)) to=\(ClockText.of(part.to, beside: now, in: zone)) first=\(part.first) last=\(part.last)"
            guard let group else { return "\(line) created=unknown" }
            let left = open(group)
            return "\(line) \(group.text(beside: now, in: zone)) "
                + (left > 0 ? "still-open=\(left)" : "finished-after=\(Int(part.to.timeIntervalSince(group.created)))s")
        }
    }
}
