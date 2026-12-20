import Foundation

/// What was read of the audio of a recording, and for which of its files.
public struct KnownStretchAudio: Equatable, Sendable {
    let path: String?
    let anchors: [ClockAnchor]
    public let audio: StretchAudio

    public init(_ audio: StretchAudio, of recording: LibraryRecording) {
        path = recording.mediaRelativePath
        anchors = recording.clockAnchors
        self.audio = audio
    }

    public func isCurrent(for recording: LibraryRecording) -> Bool { recording.mediaRelativePath == path }

    /// What was read, if it still tells where this recording can be cut. A Pendant recording that has only grown at its
    /// end since keeps its page starts. The action reads the audio again and refuses a plan that is not true any more.
    public func audio(for recording: LibraryRecording) -> StretchAudio? {
        if isCurrent(for: recording) { return audio }
        guard audio.problem == nil, audio.pageStarts != nil, ClockAnchor.extends(anchors, by: recording.clockAnchors) else { return nil }
        var old = audio
        old.hasGrown = true
        return old
    }
}

/// The audio that a plan is made for. The Day view and the action read it in the same way, so they get the same plan.
public struct StretchAudio: Equatable, Sendable {
    public let seconds: TimeInterval
    /// Where each Pendant page with sound starts. A cut can only fall there. Nil for audio that can be cut anywhere.
    public let pageStarts: [TimeInterval]?
    /// Why the audio cannot be cut. Nil when it can.
    public let problem: String?
    /// The recording is longer now than when this was read. It is good for a stretch that ends before its last page.
    var hasGrown = false

    public init(seconds: TimeInterval, pageStarts: [TimeInterval]? = nil, problem: String? = nil) {
        self.seconds = seconds
        self.pageStarts = pageStarts
        self.problem = problem
    }
}

/// The audio that really goes when a selected stretch is deleted or cut out: after the edges have moved to where a cut
/// can fall. The buttons, the dialog and the action all use this, and nothing else.
public struct StretchPlan: Equatable, Sendable {
    /// The shortest stretch. The cut of a Mac capture has the same limit.
    public static let minimumSeconds: TimeInterval = 1
    /// A time of day is exact to a few ten-millionths of a second only, so every limit needs a little room.
    static let tolerance: TimeInterval = 0.001

    public static let changedProblem = "The recording is not the same as when you chose this stretch, so nothing was changed. Look at it again, then repeat."

    /// What the user selected on the clock.
    public let selection: DateInterval
    /// The audio that goes.
    public let from: TimeInterval
    public let to: TimeInterval
    /// The cuts that this needs. Nil where the stretch goes to the start or the end of the recording.
    public let cutStart: TimeInterval?
    public let cutEnd: TimeInterval?
    /// The time of day of the first and the last sound that goes.
    public let start: Date
    public let end: Date
    /// Sound that goes although it was not selected, and selected sound that stays at the start and at the end.
    public let outside: TimeInterval
    public let keptAtStart: TimeInterval
    public let keptAtEnd: TimeInterval

    public var seconds: TimeInterval { to - from }
    public var isWhole: Bool { cutStart == nil && cutEnd == nil }
    public var cutTimes: [TimeInterval] { [cutStart, cutEnd].compactMap { $0 } }

    /// The plan is still what the user confirmed.
    public func isTrue(of recording: LibraryRecording, audio: StretchAudio) -> Bool {
        recording.plan(for: selection, audio: audio) == .plan(self)
    }

    /// How the sound that goes differs from the selection. Nil when it does not.
    public var difference: String? {
        let parts = [
            outside >= 0.05 ? String(format: "This takes %.1f s of sound outside your selection.", outside) : nil,
            keptAtStart >= 0.05 ? String(format: "The first %.1f s of your selection stay.", keptAtStart) : nil,
            keptAtEnd >= 0.05 ? String(format: "The last %.1f s of your selection stay.", keptAtEnd) : nil
        ].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// The piece that goes is the recording itself, so its notes and tasks must first move to what is left. Not when all
    /// of it goes: then the user confirmed that they go too.
    public var leavesNotesBehind: Bool { cutStart == nil && !isWhole }
}

/// The plan for a selected stretch, or why there is none.
public enum StretchOutcome: Equatable, Sendable {
    public enum Refusal: Equatable, Sendable {
        case sound(StretchSound)
        case audio(String)
        case notRead
        case lessThanOnePage
        case onePage
        case firstPage
        case mostlyOutside
    }

    case plan(StretchPlan)
    case refused(Refusal)

    public static let lessThanOnePageProblem = "Select a longer stretch. It must have at least one Pendant page (about 1.5 seconds)."
    public static let transcribingProblem = "Wait for the transcription to finish first"
    public static let mostlyOutsideProblem = "Most of the sound that would go is outside your selection. Select a longer stretch."
    public static let onePageProblem = "This recording has only one Pendant page with sound, and a page cannot be cut."
    public static let firstPageProblem = "A cut cannot fall inside the first Pendant page with sound. Move the edge of the stretch to the start of the recording, or to a later time."

    public func problem(for action: StretchSound.Action) -> String? {
        switch self {
        case .plan(let plan): action == .cut && plan.isWhole ? "That is the whole recording" : nil
        case .refused(.sound(let sound)): sound.problem(for: action)
        case .refused(.audio(let problem)): problem
        case .refused(.notRead): "The audio of this recording is still being read."
        case .refused(.lessThanOnePage): Self.lessThanOnePageProblem
        case .refused(.onePage): Self.onePageProblem
        case .refused(.firstPage): Self.firstPageProblem
        case .refused(.mostlyOutside): Self.mostlyOutsideProblem
        }
    }
}

public extension LibraryRecording {
    /// Why this recording cannot be cut (or have a stretch deleted), or nil if it can.
    var cutBlocker: String? {
        guard mediaRelativePath != nil else { return "The audio was deleted, so this recording can't be cut." }
        if case .imported = source { return "Imported recordings can't be cut." }
        return nil
    }

    /// The audio that really goes when `selection` is cut out or deleted. In a Pendant recording each edge first moves to
    /// the nearest page start, or to the start or end of the audio. A gap on the clock is always at a page start, so an
    /// edge can reach a gap, but never take sound from its other side. Then an edge goes to the start or the end of the
    /// recording, but only when less than a second of sound would be left over there, and never over a gap.
    func plan(for selection: DateInterval, audio: StretchAudio) -> StretchOutcome {
        if let problem = audio.problem { return .refused(.audio(problem)) }
        let sound = sound(in: selection, audioSeconds: audio.seconds)
        guard case .range(let from, let to) = sound else { return .refused(.sound(sound)) }
        let length = max(audio.seconds, to), none = StretchPlan.tolerance
        var first = from, last = to
        if let pages = audio.pageStarts {
            let edges = [0] + pages.dropFirst() + [length]
            first = Self.nearest(to: from, in: edges, halfGoesUp: true)
            last = Self.nearest(to: to, in: edges, halfGoesUp: false)
            if last - first <= none { return .refused(pages.count > 1 ? .lessThanOnePage : .onePage) }
            // A first page has about 1.5 s. If it is longer, the start would move too far from the selection.
            if first <= none, from > 2 { return .refused(pages.count > 1 ? .firstPage : .onePage) }
        }
        let snap = snaps(from: first, to: last, audioSeconds: audio.seconds)
        let cutStart = snap.start ? nil : first, cutEnd = snap.end ? nil : last
        first = cutStart ?? 0
        last = cutEnd ?? length
        // Only with unusual pages, or in a very short recording.
        if min(to, last) - max(from, first) < (last - first) / 2 - none { return .refused(.mostlyOutside) }
        return .plan(StretchPlan(
            selection: selection, from: first, to: last, cutStart: cutStart, cutEnd: cutEnd,
            start: wallClock(atOffset: first), end: soundEnd(at: last, audioSeconds: audio.seconds),
            outside: max(0, from - first) + max(0, last - to), keptAtStart: max(0, first - from), keptAtEnd: max(0, to - last)
        ))
    }

    /// The edge that is nearest to `time`. `edges` are in order, from 0 to the end of the audio. In the middle between
    /// two edges `halfGoesUp` decides, so that less sound goes.
    private static func nearest(to time: TimeInterval, in edges: [TimeInterval], halfGoesUp: Bool) -> TimeInterval {
        let before = edges.last { $0 <= time + StretchPlan.tolerance } ?? 0
        guard let after = edges.first(where: { $0 > time + StretchPlan.tolerance }) else { return before }
        let down = time - before, up = after - time
        if abs(down - up) <= StretchPlan.tolerance { return halfGoesUp ? after : before }
        return down < up ? before : after
    }

    /// Whether the sound before `from`, and the sound after `to`, is too short to be left over.
    private func snaps(from: TimeInterval, to: TimeInterval, audioSeconds: TimeInterval?) -> (start: Bool, end: Bool) {
        let none = StretchPlan.tolerance, enough = StretchPlan.minimumSeconds - none
        let bursts = bursts(audioSeconds: audioSeconds)
        let length = bursts.last?.audioEnd ?? 0
        let gaps = bursts.dropFirst().map(\.audioStart)
        let before = from, after = length - to
        return (before <= none || before < enough && !gaps.contains { $0 > none && $0 <= from + none },
                after <= none || after < enough && !gaps.contains { $0 >= to - none && $0 < length - none })
    }

    /// The time of day where the sound before `offset` ends. After a gap `wallClock(atOffset:)` gives the time of the
    /// sound that follows.
    private func soundEnd(at offset: TimeInterval, audioSeconds: TimeInterval?) -> Date {
        guard let piece = clockPieces(audioSeconds: audioSeconds).last(where: { $0.audioStart < offset }) else { return wallClock(atOffset: offset) }
        return piece.wallStart.addingTimeInterval(offset - piece.audioStart)
    }

    /// The selection has all the sound of this recording, but for less than a second that a plan would take along too.
    func isCovered(by selection: DateInterval, audioSeconds: TimeInterval?) -> Bool {
        guard let span = wallSpan(audioSeconds: audioSeconds) else { return false }
        if selection.start <= span.start, selection.end >= span.end { return true }
        guard case .range(let from, let to) = sound(in: selection, audioSeconds: audioSeconds) else { return false }
        let snap = snaps(from: from, to: to, audioSeconds: audioSeconds)
        return snap.start && snap.end
    }
}

/// Where the audio of a Mac capture is cut for these times: their places in `times`, in time order. A cut that would
/// leave a piece shorter than `StretchPlan.minimumSeconds` is left out.
public func captureCuts(at times: [TimeInterval], seconds: TimeInterval) -> [Int] {
    let enough = StretchPlan.minimumSeconds - StretchPlan.tolerance
    var previous: TimeInterval = 0
    return times.indices.sorted { times[$0] < times[$1] }.filter { index in
        guard times[index] - previous >= enough, seconds - times[index] >= enough else { return false }
        previous = times[index]
        return true
    }
}
