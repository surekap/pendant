import Foundation

/// A place where one recording is cut in two. `time` is where the user cut, in transcript seconds;
/// `audioOffset` is where the new audio really starts (the page boundary at or just before `time`).
public struct TranscriptCut: Equatable, Sendable {
    public let time: TimeInterval
    public let audioOffset: TimeInterval

    public init(time: TimeInterval, audioOffset: TimeInterval) {
        self.time = time
        self.audioOffset = audioOffset
    }
}

public extension Array where Element == TranscriptSegment {
    /// The same lines `seconds` later (or earlier, if negative), never before 0.
    func shifted(by seconds: TimeInterval) -> [TranscriptSegment] {
        map { $0.moved(from: $0.startTime + seconds, to: $0.endTime + seconds) }
    }

    /// Splits the transcript at each cut: `cuts.count + 1` pieces, each with the lines in the same order. A line goes to
    /// the piece that has the most of its sound. When two have the same, it goes to the earlier one, where it starts.
    /// Its times are then in the audio of that piece, and never outside it. Cuts may be given in any order.
    /// With `deleted`, the piece that is deleted next, a line goes there only when that piece has more than half of its
    /// sound. Otherwise it goes to the piece that has the most of the sound that is left.
    func cut(at cuts: [TranscriptCut], deleting deleted: Int? = nil) -> [[TranscriptSegment]] {
        let starts = [0] + cuts.sorted { $0.time < $1.time }.map(\.audioOffset)
        func end(_ piece: Int) -> TimeInterval { piece + 1 < starts.count ? starts[piece + 1] : .infinity }
        var pieces = [[TranscriptSegment]](repeating: [], count: starts.count)
        for line in self {
            let first = starts.lastIndex { $0 <= line.startTime } ?? 0, length = line.endTime - line.startTime
            func sound(_ piece: Int) -> TimeInterval { Swift.min(line.endTime, end(piece)) - Swift.max(line.startTime, starts[piece]) }
            var place = first
            if let deleted, sound(deleted) > length / 2 + 0.001 {
                place = deleted
            } else if length > 0.001 {
                var most: TimeInterval = 0
                for piece in starts.indices where piece >= first && piece != deleted && sound(piece) > most + 0.001 {
                    (place, most) = (piece, sound(piece))
                }
            }
            pieces[place].append(line.moved(from: Swift.max(line.startTime, starts[place]) - starts[place],
                                            to: Swift.min(line.endTime, end(place)) - starts[place]))
        }
        return pieces
    }
}

extension TranscriptSegment {
    /// The same line at another time.
    func moved(from start: TimeInterval, to end: TimeInterval) -> TranscriptSegment {
        TranscriptSegment(id: id, startTime: start, endTime: end, text: text, speaker: speaker, language: language)
    }
}
