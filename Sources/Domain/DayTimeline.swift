import Foundation

/// A stretch of a recording that was recorded without a break: the pendant sends its audio in bursts, and the
/// audio file has no silence between them, so a burst has a place in the audio and a place on the clock.
public struct Burst: Equatable, Sendable {
    public let audioStart: TimeInterval
    public let audioEnd: TimeInterval
    public let wallStart: Date
    public let wallEnd: Date

    public init(audioStart: TimeInterval, audioEnd: TimeInterval, wallStart: Date, wallEnd: Date) {
        self.audioStart = audioStart
        self.audioEnd = audioEnd
        self.wallStart = wallStart
        self.wallEnd = wallEnd
    }
}

public enum RangeEdge: Sendable { case start, end }

public extension LibraryRecording {
    /// The audio from one clock anchor to the next: inside it the clock and the audio run together. These are the steps
    /// of `wallClock(atOffset:)`, so a time of day that is looked up in them is the time that it shows. `audioSeconds`
    /// is the length of the audio file when known. One piece for all of the audio when there are no anchors.
    internal func clockPieces(audioSeconds: TimeInterval? = nil) -> [Burst] {
        guard let last = clockAnchors.last else {
            let length = audioSeconds ?? duration ?? 0
            return length > 0 ? [Burst(audioStart: 0, audioEnd: length, wallStart: startedAt, wallEnd: startedAt.addingTimeInterval(length))] : []
        }
        let audioEnd = Swift.max(audioSeconds ?? (last.audioOffset + 1.5), last.audioOffset)
        return clockAnchors.indices.compactMap { index in
            let anchor = clockAnchors[index], isLast = index == clockAnchors.count - 1
            // Audio before the first anchor has that anchor's clock.
            let start = index == 0 ? Swift.min(0, anchor.audioOffset) : anchor.audioOffset
            let end = isLast ? audioEnd : clockAnchors[index + 1].audioOffset
            guard end > start || isLast else { return nil }
            return Burst(audioStart: start, audioEnd: end, wallStart: anchor.wallTime.addingTimeInterval(start - anchor.audioOffset),
                         wallEnd: anchor.wallTime.addingTimeInterval(end - anchor.audioOffset))
        }
    }

    /// The recording's bursts, in order. A new burst starts where the clock between two pages ran more than a second
    /// ahead of the audio between them, or more than a second behind it. Inside a burst the clock can still drift, so
    /// bursts are for drawing: `audioOffset(atWallClock:)` and `sound(in:)` follow the clock page by page.
    func bursts(audioSeconds: TimeInterval? = nil) -> [Burst] {
        var result: [Burst] = []
        for piece in clockPieces(audioSeconds: audioSeconds) {
            if let burst = result.last, abs(piece.wallStart.timeIntervalSince(burst.wallEnd)) <= 1 {
                result[result.count - 1] = Burst(audioStart: burst.audioStart, audioEnd: piece.audioEnd, wallStart: burst.wallStart, wallEnd: piece.wallEnd)
            } else {
                result.append(piece)
            }
        }
        return result
    }

    /// The earliest to the latest sound on the clock, also when the clock was set back; nil when nothing is known.
    func wallSpan(audioSeconds: TimeInterval? = nil) -> DateInterval? {
        let pieces = clockPieces(audioSeconds: audioSeconds)
        guard let start = pieces.map(\.wallStart).min(), let end = pieces.map(\.wallEnd).max(), end >= start else { return nil }
        return DateInterval(start: start, end: end)
    }

    /// The position in the audio of a time of day: the inverse of `wallClock(atOffset:)`. A time without sound has no
    /// audio, so a start edge moves to the next sound on the clock and an end edge back to the previous one; a time
    /// before the recording clamps a start edge to the beginning and one after it clamps an end edge to the end.
    /// A range edge that falls entirely outside the recording gives nil. Where the clock was behind the audio, a time can
    /// be in two places: this gives the first. For a range use `sound(in:)`, which knows when that is not certain.
    func audioOffset(atWallClock time: Date, edge: RangeEdge, audioSeconds: TimeInterval? = nil) -> TimeInterval? {
        let pieces = clockPieces(audioSeconds: audioSeconds)
        if let piece = pieces.first(where: { $0.wallStart <= time && time < $0.wallEnd }) {
            return piece.audioStart + time.timeIntervalSince(piece.wallStart)
        }
        switch edge {
        case .start:
            if let next = pieces.filter({ $0.wallStart >= time }).min(by: { $0.wallStart < $1.wallStart }) { return next.audioStart }
            return pieces.filter { $0.wallEnd == time }.map(\.audioEnd).max() // the very end of the sound
        case .end:
            return pieces.filter { $0.wallEnd <= time }.max { $0.wallEnd < $1.wallEnd }?.audioEnd
                ?? pieces.filter { $0.wallStart == time }.map(\.audioStart).min()
        }
    }
}

public extension Collection where Element == LibraryRecording {
    /// Recordings whose sound overlaps the given stretch of time (a day), in order of start.
    func overlapping(_ interval: DateInterval, audioSeconds: (LibraryRecording) -> TimeInterval? = { _ in nil }) -> [LibraryRecording] {
        compactMap { recording -> (LibraryRecording, Date)? in
            guard let span = recording.wallSpan(audioSeconds: audioSeconds(recording)), span.intersection(with: interval) != nil else { return nil }
            return (recording, span.start)
        }.sorted { $0.1 < $1.1 }.map(\.0)
    }
}
