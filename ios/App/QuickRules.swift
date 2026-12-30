import Domain
import Foundation
import PendantKit

/// What a recording of the Mac shows of the drafts.
enum QuickShown: Equatable {
    case none
    /// `isFinal`: the Mac will not replace it by itself.
    case draft([QuickText.Line], isFinal: Bool)
    /// The Mac has the text of the first part. These lines are after it.
    case rest([QuickText.Line], from: Date)
    /// The Mac has some text, but it does not say of which part.
    case restWaits
}

/// The Mac can cut or join a recording in another way than this iPhone. So the clock tells which lines belong to it.
enum QuickRules {
    /// The sound of a page.
    private static let page: TimeInterval = 1.5
    private static let slack: TimeInterval = 2

    static func shown(_ recording: LibraryRecording, in texts: [QuickText]) -> QuickShown {
        guard recording.processingState != .ready, let span = span(recording) else { return .none }
        if recording.transcriptSegments.isEmpty { return .draft(lines(in: span, of: texts), isFinal: isFinal(recording)) }
        guard recording.transcribedThrough != nil else { return isFinal(recording) ? .none : .restWaits }
        guard let rest = waits(recording) else { return .none }
        let through = recording.transcribedThrough ?? 0
        // A clock that was set back gives lines of the first part the same time. Their page tells.
        return .rest(lines(in: rest, of: texts).filter { QuickSound.exactPlace(of: $0, in: recording.clockAnchors).map { $0 > through - 0.01 } ?? true }, from: rest.start)
    }

    /// The Mac will not make a text by itself.
    static func isFinal(_ recording: LibraryRecording) -> Bool { recording.processingState == .failed || recording.skipTranscription }

    /// The Mac has the sound of this iPhone, and no text yet.
    static func showsOwnDraft(_ recording: LibraryRecording) -> Bool { recording.processingState != .ready && recording.transcriptSegments.isEmpty }

    /// The lines that a row of the list shows and the search finds.
    /// `own`: the draft of the sound that this iPhone has for this row, by its ID.
    static func lines(of row: LibraryDays.Row, in texts: [QuickText], own: [QuickText.Line] = []) -> [QuickText.Line] {
        // Its own lines: another recording can have the same time.
        if case .sound(let one) = row { return one.lines }
        if case .recording(let one) = row, !own.isEmpty { return showsOwnDraft(one) ? own : [] }
        guard !texts.isEmpty else { return [] }
        switch row {
        case .sound, .file: return []
        case .local(let one): return lines(in: one.span, of: texts)
        case .recording(let one):
            switch shown(one, in: texts) {
            case .draft(let lines, _), .rest(let lines, _): return lines
            case .none, .restWaits: return []
            }
        }
    }

    /// The sound for which the Mac has no text yet, or could not make one.
    static func waits(_ recording: LibraryRecording) -> DateInterval? {
        guard recording.processingState != .ready, let span = span(recording) else { return nil }
        if recording.transcriptSegments.isEmpty { return span }
        guard let through = recording.transcribedThrough else { return nil }
        guard var rest = clock(of: recording.clockAnchors, from: through) else {
            let start = recording.wallClock(atOffset: through)
            return span.end.timeIntervalSince(start) > page + 0.01 ? DateInterval(start: start, end: span.end) : nil
        }
        rest.end = max(rest.start, min(rest.end, span.end))
        return rest.duration > page + 0.01 ? rest : nil
    }

    /// The earliest to the latest clock of the sound after `from`, also when the clock was set back. Nil without such sound.
    static func clock(of anchors: [ClockAnchor], from: TimeInterval = 0, seconds: TimeInterval? = nil) -> DateInterval? {
        var start = Date.distantFuture, end = Date.distantPast
        for (index, anchor) in anchors.enumerated() {
            let next = index + 1 < anchors.count ? anchors[index + 1].audioOffset : max(seconds ?? 0, anchor.audioOffset + (seconds == nil ? page : 0))
            guard next > from + 0.01 else { continue }
            start = min(start, anchor.wallTime.addingTimeInterval(max(0, from - anchor.audioOffset)))
            end = max(end, anchor.wallTime.addingTimeInterval(next - anchor.audioOffset))
        }
        return end > start ? DateInterval(start: start, end: end) : nil
    }

    /// After a cut, the end or the page times can still be those of the whole recording. The earlier one is right.
    static func span(_ recording: LibraryRecording) -> DateInterval? {
        guard case .pendant = recording.source, let sound = recording.wallSpan() else { return nil }
        let end = recording.endedAt.map { min(sound.end, $0.addingTimeInterval(page)) } ?? sound.end
        return DateInterval(start: sound.start, end: max(sound.start, end))
    }

    static func lines(in span: DateInterval, of texts: [QuickText]) -> [QuickText.Line] {
        texts.flatMap(\.lines).filter { $0.start >= span.start && $0.start < span.end }.sorted { $0.start < $1.start }
    }

    /// A live text does not count: it can have holes.
    static func isCovered(_ span: DateInterval, by texts: [QuickText]) -> Bool {
        texts.contains { !$0.isLive && $0.span.start <= span.start.addingTimeInterval(slack) && $0.span.end >= span.end.addingTimeInterval(-slack) }
    }

    /// Without the drafts that nothing needs any more. Only with a library of the Mac.
    static func cleaned(_ texts: [QuickText], recordings: [LibraryRecording], imported: [String: Int]) -> [QuickText] {
        let waiting = recordings.compactMap(waits)
        return texts.filter { text in
            text.pages.contains { $0.pageIndex > imported["\($0.sessionID)/\($0.runID)"] ?? -1 }
                || waiting.contains { $0.start < text.span.end && text.span.start < $0.end }
        }
    }

    /// What became of a recording after the import: the one with its start, or the first one with some of its sound.
    static func recording(of local: LocalRecording, in recordings: [LibraryRecording]) -> LibraryRecording? {
        // The page times of a large library take long to read, so first the start and the end. A clock can be an hour wrong.
        let near = recordings.filter { $0.startedAt < local.end.addingTimeInterval(3_600) && ($0.endedAt ?? .distantFuture) > local.start.addingTimeInterval(-3_600) }
        let all = near.compactMap { one in span(one).map { (one, $0) } }.filter { $0.1.start < local.end && local.start < $0.1.end }.sorted { $0.1.start < $1.1.start }
        return (all.last { $0.1.start <= local.start.addingTimeInterval(0.01) } ?? all.first)?.0
    }

    /// Where a line is in the sound of the Mac.
    static func place(of line: QuickText.Line, in recording: LibraryRecording) -> TimeInterval {
        QuickSound.exactPlace(of: line, in: recording.clockAnchors) ?? recording.audioOffset(atWallClock: line.start, edge: .start) ?? 0
    }

    /// The newest recording of the Pendant, when it waits for the text of the Mac.
    static func newest(_ recordings: [LibraryRecording], _ local: [LocalRecording]) -> LibraryDays.Row? {
        let ofThePendant = recordings.filter { if case .pendant = $0.source { true } else { false } }
        guard let newest = (ofThePendant.map(LibraryDays.Row.recording) + local.map(LibraryDays.Row.local)).max(by: { $0.start < $1.start }) else { return nil }
        if case .recording(let one) = newest, isFinal(one) || waits(one) == nil { return nil }
        return newest
    }

    static func adding(_ new: QuickText, to texts: [QuickText]) -> [QuickText] { removing(new.span, from: texts.filter { $0.id != new.id }) + [new] }

    static func removing(_ span: DateInterval, from texts: [QuickText]) -> [QuickText] {
        texts.compactMap { text in
            if isCovered(text.span, by: span) { return nil }
            var text = text
            text.lines.removeAll { $0.start >= span.start && $0.start < span.end }
            return text
        }
    }

    private static func isCovered(_ inner: DateInterval, by outer: DateInterval) -> Bool {
        outer.start <= inner.start.addingTimeInterval(slack) && outer.end >= inner.end.addingTimeInterval(-slack)
    }
}
