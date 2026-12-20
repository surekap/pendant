import Foundation

/// One recording on the day's lane: where its sound falls on the clock.
public struct DayBlock: Identifiable, Equatable, Sendable {
    public let recording: LibraryRecording
    /// From the first sound to the last, inside the day.
    public let span: DateInterval
    public let bursts: [Burst]
    public var id: UUID { recording.id }

    /// The recordings with audio in `day`, in order of start. `audioSeconds` is asked once for each recording.
    public static func blocks(of recordings: [LibraryRecording], in day: DateInterval, audioSeconds: (LibraryRecording) -> TimeInterval?) -> [DayBlock] {
        recordings.compactMap { recording -> (block: DayBlock, start: Date)? in
            guard recording.mediaRelativePath != nil else { return nil }
            let seconds = audioSeconds(recording)
            guard let span = recording.wallSpan(audioSeconds: seconds), let inside = span.intersection(with: day) else { return nil }
            return (DayBlock(recording: recording, span: inside, bursts: recording.bursts(audioSeconds: seconds)), span.start)
        }.sorted { $0.start < $1.start }.map(\.block)
    }
}

/// What Delete removes.
public enum DayDelete: Equatable, Sendable {
    case recordings([LibraryRecording])
    case stretch(LibraryRecording, StretchPlan)
}

/// What the selection in the Day view means. It is made once for each time the view is drawn, and the buttons, the delete
/// key, the bar and the dialog all read it.
public struct DaySelection: Equatable, Sendable {
    public let interval: DateInterval
    /// Recordings that the selection has from end to end. A recording that crosses midnight only counts when the whole
    /// of it is selected, not just today's part.
    public let covered: [DayBlock]
    /// The one recording that the selection is in, and the plan for the stretch of it that is selected.
    public let block: DayBlock?
    public let outcome: StretchOutcome?

    /// `audio` has nothing for a recording whose audio was not read yet.
    public init(_ interval: DateInterval, blocks: [DayBlock], audio: [UUID: StretchAudio], audioSeconds: (LibraryRecording) -> TimeInterval?) {
        self.interval = interval
        covered = blocks.filter { $0.recording.isCovered(by: interval, audioSeconds: audioSeconds($0.recording)) }
        // A drag that runs past a recording's edge (into the quiet before or after it) still counts as being in it.
        var hits = blocks.compactMap { block in
            interval.intersection(with: block.span).flatMap { $0.duration >= StretchPlan.minimumSeconds - StretchPlan.tolerance ? (block: block, stretch: $0) : nil }
        }
        // A very short selection is still in its recording: then the reason is the length, not the place.
        if hits.isEmpty, interval.duration > 0 {
            hits = blocks.filter { $0.span.start <= interval.start && interval.end <= $0.span.end }.map { ($0, interval) }
        }
        let hit = hits.count == 1 ? hits[0] : nil
        block = hit?.block
        outcome = hit.map { hit in audio[hit.block.id].map { hit.block.recording.plan(for: hit.stretch, audio: $0) } ?? .refused(.notRead) }
    }

    /// Why the selected stretch cannot be cut out or deleted. Nil when it can, and when it is not in one recording.
    public func problem(for action: StretchSound.Action) -> String? {
        if action == .delete, !covered.isEmpty { return nil }
        return block?.recording.cutBlocker ?? outcome?.problem(for: action)
    }

    /// What Delete would remove now. Nil when the button and the key must do nothing.
    public func delete(whileCutting isCutting: Bool) -> DayDelete? {
        if !covered.isEmpty { return .recordings(covered.map(\.recording)) }
        guard !isCutting, problem(for: .delete) == nil, let block, case .plan(let plan) = outcome else { return nil }
        return .stretch(block.recording, plan)
    }
}
