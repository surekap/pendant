import Foundation

/// Recognising the same person across recordings from the diarizer's speaker embeddings. Pure maths: where the
/// vectors come from (and the audio) stays in the app target.
public enum VoicePrints {
    /// Cosine similarity at or above which a voice counts as a known person's.
    // ponytail: calibration knob, a guess. Tune on real pendant audio; too low names the wrong person.
    public static let matchThreshold: Float = 0.75

    /// How much better the best person must fit than the second-best one. With less, the voice gets no name.
    public static let matchLead: Float = 0.05

    public static func similarity(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var dot: Float = 0, na: Float = 0, nb: Float = 0
        for i in a.indices { dot += a[i] * b[i]; na += a[i] * a[i]; nb += b[i] * b[i] }
        guard na > 0, nb > 0 else { return 0 }
        return dot / (na.squareRoot() * nb.squareRoot())
    }

    private static func unit(_ v: [Float]) -> [Float]? {
        let norm = v.reduce(0) { $0 + $1 * $1 }.squareRoot()
        return norm > 0 ? v.map { $0 / norm } : nil
    }

    /// One print per person: the mean of that name's confirmed voices. A guessed name never counts, so a wrong
    /// guess cannot teach the next one.
    public static func people(in recordings: [LibraryRecording]) -> [String: [Float]] { people(in: recordings.map(\.marked)) }

    static func people(in transcripts: [MarkedTranscript]) -> [String: [Float]] {
        var sums: [String: [Float]] = [:]
        for transcript in transcripts {
            for (label, print) in transcript.prints {
                guard !transcript.guessed.contains(label),
                      let name = transcript.names[label], !name.isEmpty, let v = unit(print) else { continue }
                if let sum = sums[name] {
                    guard sum.count == v.count else { continue }
                    sums[name] = zip(sum, v).map(+)
                } else {
                    sums[name] = v
                }
            }
        }
        return sums.compactMapValues(unit)
    }

    /// Which label is which known person: best matches first, each label and each name used once. A label gets only the
    /// name of the person who fits best, and only with a clear lead over every other person.
    public static func guessNames(prints: [String: [Float]], people: [String: [Float]], threshold: Float = matchThreshold) -> [String: String] {
        var pairs: [(label: String, name: String, score: Float)] = []
        for (label, print) in prints {
            let scores = people.map { (name: $0.key, score: similarity(print, $0.value)) }
                .sorted { $0.score != $1.score ? $0.score > $1.score : $0.name < $1.name }
            guard let best = scores.first, best.score >= threshold else { continue }
            if scores.count > 1, best.score - scores[1].score < matchLead { continue }
            pairs.append((label, best.name, best.score))
        }
        pairs.sort { $0.score != $1.score ? $0.score > $1.score : ($0.label, $0.name) < ($1.label, $1.name) }
        var result: [String: String] = [:]
        var taken = Set<String>()
        for pair in pairs where result[pair.label] == nil && !taken.contains(pair.name) {
            result[pair.label] = pair.name
            taken.insert(pair.name)
        }
        return result
    }
}

extension Array where Element == TranscriptSegment {
    /// The label ("Speaker 2") each diarizer span id ended up as, from the lines it overlaps most. Spans that
    /// overlap no labelled line are left out.
    public func labels(for spans: [SpeakerSpan]) -> [String: String] {
        var votes: [String: [String: TimeInterval]] = [:]
        for line in self {
            guard let label = line.speaker else { continue }
            for span in spans {
                let shared = Swift.min(line.endTime, span.end) - Swift.max(line.startTime, span.start)
                if shared > 0 { votes[span.id, default: [:]][label, default: 0] += shared }
            }
        }
        return votes.compactMapValues { $0.max { $0.value != $1.value ? $0.value < $1.value : $0.key > $1.key }?.key }
    }
}
