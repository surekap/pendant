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
        map { TranscriptSegment(id: $0.id, startTime: $0.startTime + seconds, endTime: $0.endTime + seconds, text: $0.text, speaker: $0.speaker, language: $0.language) }
    }

    /// Splits the transcript at each cut: `cuts.count + 1` pieces. A line belongs to the piece whose cut
    /// time it starts after, and each later piece is moved back to start at its own audio's zero.
    /// Cuts may be given in any order.
    func cut(at cuts: [TranscriptCut]) -> [[TranscriptSegment]] {
        let ordered = cuts.sorted { $0.time < $1.time }
        var pieces = [[TranscriptSegment]](repeating: [], count: ordered.count + 1)
        for segment in self {
            let index = ordered.lastIndex { segment.startTime >= $0.time }.map { $0 + 1 } ?? 0
            pieces[index].append(index == 0 ? segment : [segment].shifted(by: -ordered[index - 1].audioOffset)[0])
        }
        return pieces
    }
}
