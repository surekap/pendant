import Foundation

/// What a stretch of time that the user selected in a recording has for a cut or a delete.
public enum StretchSound: Equatable, Sendable {
    /// At least one second of sound: its place in the audio.
    case range(from: TimeInterval, to: TimeInterval)
    /// The stretch is in the recording, but only where nothing was recorded.
    case noSound
    /// Less than one second of sound, however long the stretch is on the clock.
    case tooShort
    /// Before or after the recording.
    case outside
    /// There is sound at that time, but the clock of the pages does not say where it is in the audio.
    case unclear

    public enum Action: Sendable { case cut, delete }

    /// Why the stretch cannot be cut out or deleted. Nil when it can.
    public func problem(for action: Action) -> String? {
        switch self {
        case .range: nil
        case .noSound: "There is no sound in that stretch, so there is nothing to \(action == .cut ? "cut out" : "delete")."
        case .tooShort: "Select at least one second of sound."
        case .outside: "Select a stretch inside one recording"
        case .unclear: "The clock times of this recording do not fit its audio there, so the stretch cannot be found for certain."
        }
    }

    /// The length of the sound, when it differs by more than a second from the length on the clock.
    public func soundSeconds(differingFrom clock: TimeInterval) -> TimeInterval? {
        guard case .range(let from, let to) = self, abs(clock - (to - from)) > 1 else { return nil }
        return to - from
    }
}

public extension LibraryRecording {
    /// Where to play from `time`, and where to stop so that nothing after `end` is played. Nil when there is no sound.
    /// When the place is not certain, this plays the first one: that does no harm, and the clock shows where it is.
    func playback(from time: Date, through end: Date?, audioSeconds: TimeInterval? = nil) -> (start: TimeInterval, stop: TimeInterval?)? {
        guard let end else { return audioOffset(atWallClock: time, edge: .start, audioSeconds: audioSeconds).map { ($0, nil) } }
        let stretch = DateInterval(start: time, end: max(time, end))
        if case .range(let from, let to) = sound(in: stretch, audioSeconds: audioSeconds) { return (from, to) }
        return audioRuns(in: stretch, audioSeconds: audioSeconds).first.map { ($0.lowerBound, $0.upperBound) }
    }

    /// The sound of this recording in a stretch of time: for each moment of the range, `wallClock(atOffset:)` is in the
    /// stretch. A stretch is never made longer to find sound. `audioSeconds` is the length of the audio file when known.
    func sound(in stretch: DateInterval, audioSeconds: TimeInterval? = nil) -> StretchSound {
        // A time of day is exact to a few ten-millionths of a second only, so one second needs a little room.
        let enough = 1 - Self.clockTolerance
        let runs = audioRuns(in: stretch, audioSeconds: audioSeconds)
        guard let first = runs.first, let last = runs.last else {
            guard let span = wallSpan(audioSeconds: audioSeconds), stretch.start < span.end, stretch.end > span.start else { return .outside }
            return .noSound
        }
        // Where the clock was behind the audio, the stretch can be in more than one place. Pages that overlap a little
        // give the longest run, which leaves selected sound out but takes none from outside. Places that are further
        // from each other could both be meant.
        let length = { (run: ClosedRange<TimeInterval>) in run.upperBound - run.lowerBound }
        let longest = runs.dropFirst().reduce(first) { length($1) > length($0) ? $1 : $0 }
        if last.upperBound - first.lowerBound - length(longest) > 2 { return .unclear }
        if length(longest) >= enough { return .range(from: longest.lowerBound, to: longest.upperBound) }
        return runs.map(length).reduce(0, +) >= enough ? .unclear : .tooShort
    }

    private static var clockTolerance: TimeInterval { 0.001 }

    /// The parts of the audio whose clock times are in the stretch, in the order of the audio. Pages that follow each
    /// other there are one run, also over a gap on the clock.
    private func audioRuns(in stretch: DateInterval, audioSeconds: TimeInterval?) -> [ClosedRange<TimeInterval>] {
        var runs: [ClosedRange<TimeInterval>] = []
        for piece in clockPieces(audioSeconds: audioSeconds) where piece.wallEnd > stretch.start && piece.wallStart < stretch.end {
            let from = piece.audioStart + max(0, stretch.start.timeIntervalSince(piece.wallStart))
            let to = min(piece.audioEnd, piece.audioStart + stretch.end.timeIntervalSince(piece.wallStart))
            guard to > from else { continue }
            if let run = runs.last, from - run.upperBound <= Self.clockTolerance {
                runs[runs.count - 1] = run.lowerBound...to
            } else {
                runs.append(from...to)
            }
        }
        return runs.filter { $0.upperBound - $0.lowerBound > Self.clockTolerance }
    }
}
