import Domain
import Foundation

/// The times of the recordings that were in the library of the Mac. A recording that a person deletes there is gone from the
/// next library without a word, but the drafts and the live text of its time are still on this iPhone. The assistant must know
/// that they are closed. It holds only IDs and times.
@MainActor
final class SeenRecordings {
    struct Row: Codable, Equatable, Sendable {
        var id: UUID
        var start: Date
        var end: Date
        var isPrivate: Bool
        var isPendant: Bool
        var span: DateInterval { DateInterval(start: start, end: max(start, end)) }
    }

    /// Longer than the time in which drafts and live text can go out. A private time stays for ever, because the assistant can
    /// look in older recordings: another device can have recorded the same talk, and its text is still in the library.
    nonisolated static let keeps: TimeInterval = 72 * 3_600
    /// `looked`: from when the newest library was that this list knows.
    private struct File: Codable { var since: Date, looked: Date?, rows: [Row] }

    private(set) var rows: [Row] = []
    /// Since this time, each private recording that this iPhone saw has a row here, also after its deletion. Nil before `open`.
    /// The iPhone sees only the libraries that it gets: a mark and a deletion between two of them stay unknown. So a long
    /// time without a library moves this date on.
    private(set) var since: Date?
    private var looked: Date?, written: Date?
    /// The first version kept the end of a private recording with the talk after it, so such an end can move back without a cut.
    private var isFirstVersion: Set<UUID> = []
    var note: (String) -> Void = { _ in }
    private var file: URL?
    /// False: the file is damaged, or the last write failed. Then the next look writes again.
    private var isOnDisk = true

    func open(file: URL, now: Date = .now) {
        self.file = file
        guard FileManager.default.fileExists(atPath: file.path) else {
            // Nobody knows what was deleted before the first look.
            (since, isOnDisk) = (now.addingTimeInterval(-AssistantSources.drafts), false)
            return
        }
        do {
            let data = try Data(contentsOf: file)
            if let new = try? JSONDecoder().decode(File.self, from: data) { (since, looked, written, rows) = (new.since, new.looked, new.looked, new.rows + rows) } else {
                // A list of the version that kept each time for 72 hours only.
                rows = try JSONDecoder().decode([Row].self, from: data) + rows
                (since, isOnDisk, isFirstVersion) = (now.addingTimeInterval(-AssistantSources.drafts), false, Set(rows.map(\.id)))
            }
        } catch {
            note("the times of older recordings could not be read: \(ErrorKind.name(error))")
            (since, isOnDisk) = (now, false)
            // Nobody knows what was deleted until now, so all of it is closed: the drafts by this row, and the rest by `since`.
            rows.append(Row(id: UUID(), start: now.addingTimeInterval(-Self.keeps), end: now, isPrivate: false, isPendant: false))
        }
    }

    /// The parts of a time that no other recording has.
    private static func rest(of time: DateInterval, without others: [DateInterval]) -> [DateInterval] {
        others.reduce([time]) { left, other in
            left.flatMap { one -> [DateInterval] in
                guard other.start < one.end, other.end > one.start else { return [one] }
                return [DateInterval(start: one.start, end: max(one.start, other.start)), DateInterval(start: min(one.end, other.end), end: one.end)]
            }
        }.filter { $0.duration > AssistantSources.slack }
    }

    /// With each new state of the library, before anything else can ask.
    func look(at sources: AssistantSources) {
        guard let present = sources.present() else { return }
        if let came = sources.libraryCame {
            if let looked, let since, came.timeIntervalSince(looked) > AssistantSources.drafts {
                self.since = max(since, came.addingTimeInterval(-AssistantSources.drafts))
                isOnDisk = false
            }
            looked = max(looked ?? came, came)
            if looked!.timeIntervalSince(written ?? .distantPast) > 3_600 { isOnDisk = false }
        }
        let limit = sources.now.addingTimeInterval(-Self.keeps), ids = Set(present.map(\.id))
        var new = present
        for old in rows where old.end > limit || old.isPrivate {
            guard let one = present.first(where: { $0.id == old.id }) else {
                if !ids.contains(old.id) { new.append(old) }
                continue
            }
            // It is shorter now, and no other recording has the rest: the person cut it and deleted a part.
            let others = present.filter { $0.id != one.id && (!old.isPrivate || $0.isPrivate || $0.isPendant == old.isPendant) }.map(\.span)
            for rest in [DateInterval(start: min(old.start, one.start), end: one.start), DateInterval(start: one.end, end: max(old.end, one.end))]
            where rest.duration > AssistantSources.slack {
                for piece in Self.rest(of: rest, without: others) {
                    // What was private stays private, also when another device recorded the same talk.
                    new.append(Row(id: UUID(), start: piece.start, end: piece.end, isPrivate: old.isPrivate && !isFirstVersion.contains(old.id), isPendant: false))
                }
            }
        }
        isFirstVersion = []
        new.removeAll { $0.end <= limit && !$0.isPrivate }
        guard new != rows || !isOnDisk else { return }
        rows = new
        guard let file, let since else { return }
        do {
            try JSONEncoder().encode(File(since: since, looked: looked, rows: new)).write(to: file, options: .atomic)
            (isOnDisk, written) = (true, looked)
        } catch {
            isOnDisk = false
            note("the times of the recordings could not be written: \(ErrorKind.name(error))")
        }
    }
}
