import Foundation

/// A section of a recording that can be copied or saved on its own.
public enum LibraryExportPart: CaseIterable, Identifiable, Sendable {
    case summary, cleanText, decisions, actionItems, openQuestions, notes, transcript

    public var id: Self { self }
    public var title: String {
        switch self {
        case .summary: "Summary"
        case .cleanText: "Clean text"
        case .decisions: "Decisions"
        case .actionItems: "Action items"
        case .openQuestions: "Open questions"
        case .notes: "Notes"
        case .transcript: "Transcript"
        }
    }
}

public extension LibraryRecording {
    /// A readable Markdown copy: title, when and where, summary, tasks, notes, and the
    /// transcript with timestamps. For pasting into notes, mail or an LLM.
    func markdown() -> String { export() }

    /// The recording, or just one part of it, under its title and date. `plain` leaves out the Markdown marks;
    /// `english` takes the translated transcript when there is one.
    func export(_ only: LibraryExportPart? = nil, plain: Bool = false, english: Bool = false) -> String {
        guard !isPrivate else { return "" }
        var meta = [deviceName, startedAt.formatted(date: .abbreviated, time: .shortened)]
        if let duration { meta.append(Self.clock(duration)) }
        if !tags.isEmpty { meta.append(tags.map { "#\($0.replacingOccurrences(of: " ", with: "-"))" }.joined(separator: " ")) }
        var lines = [plain ? title : "# \(title)", "", meta.joined(separator: " · "), ""]
        for part in only.map({ [$0] }) ?? LibraryExportPart.allCases {
            let section = body(of: part, plain: plain, english: english)
            if !section.isEmpty { lines += [plain ? part.title : "## \(part.title)", ""] + section + [""] }
        }
        return lines.joined(separator: "\n")
    }

    /// Whether there is anything to copy for `part`.
    func has(_ part: LibraryExportPart) -> Bool { !body(of: part, plain: true, english: false).isEmpty }

    private func body(of part: LibraryExportPart, plain: Bool, english: Bool) -> [String] {
        switch part {
        case .summary: return latestSummary.map { [$0.text] } ?? []
        case .cleanText: return latestCleanText.map { [$0.text] } ?? []
        case .decisions: return decisions.map { "- \($0)" }
        case .actionItems:
            return actionItems.map { item in
                "- [\(item.state == .completed ? "x" : " ")] \(item.text)" + (item.owner.map { " (\($0))" } ?? "")
            }
        case .openQuestions: return openQuestions.map { "- \($0)" }
        case .notes: return notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? [] : [notes]
        case .transcript:
            let segments = english && !englishSegments.isEmpty
                ? englishSegments.filter { !hiddenSegmentIDs.contains($0.id) } : visibleSegments
            return segments.map { segment in
                let time = clockText(atOffset: segment.startTime)
                return (plain ? time : "**\(time)**") + " " + (segment.speaker.map { "\(speakerName($0)): " } ?? "") + segment.text
            }
        }
    }

    private static func clock(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        return total >= 3600
            ? String(format: "%d:%02d:%02d", total / 3600, total % 3600 / 60, total % 60)
            : String(format: "%d:%02d", total / 60, total % 60)
    }
}

/// One day's worth of recordings, for the Library list headers.
public struct LibraryDayGroup: Identifiable, Equatable, Sendable {
    public let title: String
    public let recordings: [LibraryRecording]
    public var id: String { title }

    public init(title: String, recordings: [LibraryRecording]) {
        self.title = title
        self.recordings = recordings
    }

    /// Splits an already date-sorted list into consecutive days: "Today", "Yesterday",
    /// then the weekday and date (with the year when it is not this year).
    public static func groups(
        _ recordings: [LibraryRecording], now: Date = Date(), calendar: Calendar = .current
    ) -> [LibraryDayGroup] {
        var result: [LibraryDayGroup] = []
        var currentDay: Date?
        for recording in recordings {
            let day = calendar.startOfDay(for: recording.startedAt)
            if day == currentDay, let last = result.last {
                result[result.count - 1] = LibraryDayGroup(title: last.title, recordings: last.recordings + [recording])
            } else {
                currentDay = day
                result.append(LibraryDayGroup(title: title(for: day, now: now, calendar: calendar), recordings: [recording]))
            }
        }
        return result
    }

    static func title(for day: Date, now: Date, calendar: Calendar) -> String {
        if calendar.isDate(day, inSameDayAs: now) { return "Today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(day, inSameDayAs: yesterday) {
            return "Yesterday"
        }
        var format = Date.FormatStyle(calendar: calendar).weekday(.wide).day().month(.wide)
        if !calendar.isDate(day, equalTo: now, toGranularity: .year) { format = format.year() }
        return day.formatted(format)
    }
}
