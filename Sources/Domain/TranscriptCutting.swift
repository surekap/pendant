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
    func cut(at cuts: [TranscriptCut]) -> [[TranscriptSegment]] {
        let starts = [0] + cuts.sorted { $0.time < $1.time }.map(\.audioOffset)
        func end(_ piece: Int) -> TimeInterval { piece + 1 < starts.count ? starts[piece + 1] : .infinity }
        var pieces = [[TranscriptSegment]](repeating: [], count: starts.count)
        for line in self {
            var place = starts.lastIndex { $0 <= line.startTime } ?? 0
            var most = Swift.min(line.endTime, end(place)) - line.startTime
            for piece in starts.indices where piece > place && starts[piece] < line.endTime {
                let sound = Swift.min(line.endTime, end(piece)) - starts[piece]
                if sound > most + 0.001 { (place, most) = (piece, sound) }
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
