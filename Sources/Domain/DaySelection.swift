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

    /// The selected stretch is in the recording that is transcribed now.
    private let isTranscribing: Bool

    /// `audio` has nothing for a recording whose audio was not read yet. `transcribing` is the recording that is
    /// transcribed now.
    public init(_ interval: DateInterval, blocks: [DayBlock], audio: [UUID: StretchAudio], transcribing: UUID? = nil, audioSeconds: (LibraryRecording) -> TimeInterval?) {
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
        isTranscribing = hit != nil && hit?.block.id == transcribing
        outcome = hit.map { hit in audio[hit.block.id].map { Self.outcome(hit.block.recording, hit.stretch, $0) } ?? .refused(.notRead) }
    }

    /// With audio from before the recording grew, only a plan that ends before the last page that was read is certain.
    private static func outcome(_ recording: LibraryRecording, _ stretch: DateInterval, _ audio: StretchAudio) -> StretchOutcome {
        let outcome = recording.plan(for: stretch, audio: audio)
        guard audio.hasGrown else { return outcome }
        guard case .plan(let plan) = outcome, let end = plan.cutEnd, audio.pageStarts?.contains(end) == true else { return .refused(.notRead) }
        return outcome
    }

    /// Why the selected stretch cannot be cut out or deleted. Nil when it can, and when it is not in one recording.
    public func problem(for action: StretchSound.Action) -> String? {
        if action == .delete, !covered.isEmpty { return nil }
        return block?.recording.cutBlocker ?? (isTranscribing ? StretchOutcome.transcribingProblem : nil) ?? outcome?.problem(for: action)
    }

    /// What Delete would remove now. Nil when the button and the key must do nothing.
    public func delete(whileCutting isCutting: Bool) -> DayDelete? {
        if !covered.isEmpty { return .recordings(covered.map(\.recording)) }
        guard !isCutting, problem(for: .delete) == nil, let block, case .plan(let plan) = outcome else { return nil }
        return .stretch(block.recording, plan)
    }
}
