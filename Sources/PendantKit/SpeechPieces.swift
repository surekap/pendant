import Foundation

/// A stretch of a recording that gets one language. Times are seconds of the whole file.
public struct SpeechPiece: Equatable, Sendable {
    public let start: TimeInterval
    public let end: TimeInterval
    /// Seconds in which the sound stands out from the room. An estimate: it decides where to cut, never what to leave out.
    public let speech: TimeInterval
    /// Where in the whole file somebody talks, from the first sound to the last of each utterance.
    public let voices: [Range<TimeInterval>]

    public init(start: TimeInterval, end: TimeInterval, speech: TimeInterval, voices: [Range<TimeInterval>] = []) {
        self.start = start
        self.end = end
        self.speech = speech
        self.voices = voices
    }
}

/// Cuts a recording at its pauses, so that the language of each piece can be checked on its own. People change
/// language between sentences, and a fixed grid would cut words and mix languages. The pieces hold every sound of the
/// recording: only digital silence (samples that are all the same) lies between them.
public enum SpeechPieces {
    static let frame: TimeInterval = 0.02
    /// Frames: 0.7 s, 3 s, 12 s and 28 s. An utterance of 0.7 s is a piece of its own: whisper hears the language of one short
    /// sentence well, but of two sentences in two languages it hears one, at times surely, and leaves the other one out.
    private static let fragment = 35, enough = 150, maximumSpeech = 600, maximumLength = 1_400
    private static let shortestPause = 15, longPause = 200, margin = 50, same = 5 // frames: 0.3 s, 4 s, 1 s and 0.1 s

    /// The pieces of a mono 16-bit WAV from `start` seconds to its end.
    public static func pieces(of wav: URL, from start: TimeInterval) throws -> [SpeechPiece] {
        guard let file = try? Data(contentsOf: wav, options: .mappedIfSafe),
              let layout = WhisperLanguageDetector.pcm16Layout(of: file), layout.sampleRate >= 50 else { throw LocalTranscriptionError.invalidAudio(wav) }
        let rate = Double(layout.sampleRate)
        let first = max(0, Int(start * rate)), size = Int(rate * frame)
        guard first < layout.sampleCount else { return [] }
        var levels: [Float] = []
        levels.reserveCapacity((layout.sampleCount - first) / size + 1)
        file.withUnsafeBytes { raw in
            func sample(_ index: Int) -> Int64 { Int64(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: layout.dataOffset + index * 2, as: Int16.self))) }
            var previous = sample(first)
            for from in stride(from: first, to: layout.sampleCount, by: size) {
                let to = min(from + size, layout.sampleCount)
                var sum: Int64 = 0
                // The difference between samples, not the samples: the low rumble of a room or a car says nothing about speech.
                for index in from..<to {
                    let value = sample(index)
                    sum += (value - previous) * (value - previous)
                    previous = value
                }
                levels.append(Float((Double(sum) / Double(to - from)).squareRoot()))
            }
        }
        let end = Double(layout.sampleCount) / rate
        return cut(levels: levels, frameSeconds: Double(size) / rate, from: start).map {
            SpeechPiece(start: $0.start, end: min(end, $0.end), speech: $0.speech, voices: $0.voices)
        }
    }

    private struct Span {
        var frames: Range<Int>
        /// From the first to the last frame with a voice. Empty when there is none.
        var voiced: Range<Int>
        var speech: Int
        /// Each utterance in a joined span.
        var voices: [Range<Int>]
        var quietBefore: Int { voiced.isEmpty ? frames.count : voiced.lowerBound - frames.lowerBound }
        var quietAfter: Int { voiced.isEmpty ? frames.count : frames.upperBound - voiced.upperBound }

        init(frames: Range<Int>, voiced: Range<Int>, speech: Int, voices: [Range<Int>]? = nil) {
            self.frames = frames
            self.voiced = voiced
            self.speech = speech
            self.voices = voices ?? (voiced.isEmpty ? [] : [voiced])
        }

        func joined(with next: Span) -> Span {
            let voice = voiced.isEmpty ? next.voiced : next.voiced.isEmpty ? voiced : voiced.lowerBound..<next.voiced.upperBound
            return Span(frames: frames.lowerBound..<next.frames.upperBound, voiced: voice, speech: speech + next.speech, voices: voices + next.voices)
        }
    }

    /// `levels` is the loudness of each frame, from `start` on. A level of 0 is digital silence.
    static func cut(levels: [Float], frameSeconds: TimeInterval = frame, from start: TimeInterval) -> [SpeechPiece] {
        let voiced = voicedFrames(levels)
        let spans = stretches(in: levels).flatMap { stretch in
            atPauses(stretch, levels: levels, voiced: voiced).flatMap { shortEnough($0, levels: levels) }
        }
        func time(_ frame: Int) -> TimeInterval { start + Double(frame) * frameSeconds }
        return joiningFragments(spans).map {
            SpeechPiece(start: time($0.frames.lowerBound), end: time($0.frames.upperBound), speech: Double($0.speech) * frameSeconds,
                        voices: $0.voices.map { time($0.lowerBound)..<time($0.upperBound) })
        }
    }

    /// Everything between digital silences of a pause or longer.
    private static func stretches(in levels: [Float]) -> [Range<Int>] {
        joined(levels.indices.filter { levels[$0] > 0 })
    }

    /// Ranges of frames, where a gap shorter than a pause does not end a range.
    private static func joined(_ frames: [Int]) -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        for index in frames {
            if let last = ranges.last, index - last.upperBound < shortestPause { ranges[ranges.count - 1] = last.lowerBound..<index + 1 } else { ranges.append(index..<index + 1) }
        }
        return ranges
    }

    /// Which frames are louder than the room, judged against the 30 seconds around them.
    private static func voicedFrames(_ levels: [Float]) -> [Bool] {
        var result = [Bool](repeating: false, count: levels.count)
        for block in stride(from: 0, to: levels.count, by: 500) {
            let near = levels[max(0, block - 500)..<min(levels.count, block + 1_000)].filter { $0 > 0 }.sorted()
            guard !near.isEmpty else { continue }
            let quiet = near[near.count / 10], loud = near[near.count * 9 / 10]
            // Twice the room, but not so high that fast speech without a breath, where nothing is quiet, has no voice.
            // In steady noise quiet and loud are nearly the same, and nothing stands out.
            let limit = max(loud * 0.05, min(quiet * 2, max(quiet * 1.3, loud * 0.25)))
            for index in block..<min(levels.count, block + 500) { result[index] = levels[index] > limit }
        }
        return result
    }

    private static func atPauses(_ stretch: Range<Int>, levels: [Float], voiced: [Bool]) -> [Span] {
        let voices = joined(stretch.filter { voiced[$0] })
        guard let first = voices.first, let last = voices.last else { return [Span(frames: stretch, voiced: stretch.lowerBound..<stretch.lowerBound, speech: 0)] }
        var spans: [Span] = []
        var from = stretch.lowerBound
        func quiet(to end: Int) {
            spans.append(Span(frames: from..<end, voiced: from..<from, speech: 0))
            from = end
        }
        if first.lowerBound - from > longPause { quiet(to: first.lowerBound - margin) }
        for (index, voice) in voices.enumerated() {
            let next = index + 1 < voices.count ? voices[index + 1].lowerBound : stretch.upperBound
            let isLong = next - voice.upperBound > longPause
            let end = isLong ? voice.upperBound + margin
                : voice == last ? next : quietest(voice.upperBound..<next, levels: levels, nearest: (voice.upperBound + next) / 2)
            spans.append(Span(frames: from..<end, voiced: voice, speech: voice.count))
            from = end
            if isLong { quiet(to: voice == last ? next : next - margin) }
        }
        return spans
    }

    /// Speech of more than 12 s without a pause is cut at its quietest points, and a long quiet stretch evenly.
    private static func shortEnough(_ span: Span, levels: [Float]) -> [Span] {
        guard !span.voiced.isEmpty else {
            let count = (span.frames.count + maximumLength - 1) / maximumLength
            return (0..<count).map { part in
                let lower = span.frames.lowerBound + span.frames.count * part / count
                return Span(frames: lower..<span.frames.lowerBound + span.frames.count * (part + 1) / count, voiced: lower..<lower, speech: 0)
            }
        }
        var result: [Span] = []
        var rest = span
        while rest.voiced.count > maximumSpeech {
            let from = rest.voiced.lowerBound
            let range = from + enough..<min(from + maximumSpeech, rest.voiced.upperBound - enough) + 1
            let cut = quietest(range, levels: levels, nearest: range.upperBound)
            result.append(Span(frames: rest.frames.lowerBound..<cut, voiced: from..<cut, speech: cut - from))
            rest = Span(frames: cut..<rest.frames.upperBound, voiced: cut..<rest.voiced.upperBound, speech: rest.voiced.upperBound - cut)
        }
        return result + [rest]
    }

    /// The frame in `range` with the least sound in the 0.1 s around it. Of equal ones, the one closest to `nearest`.
    private static func quietest(_ range: Range<Int>, levels: [Float], nearest: Int) -> Int {
        range.min { a, b in
            func key(_ index: Int) -> (Float, Int) { (levels[max(0, index - 2)..<min(levels.count, index + 3)].reduce(0, +), abs(index - nearest)) }
            return key(a) < key(b)
        } ?? range.lowerBound
    }

    /// Less than 0.7 s of speech says little about the language. It goes with the neighbour that is closest in time: a word
    /// after a comma belongs to that sentence, not to the next speaker. With both about as close, it goes forward when the one
    /// before has enough speech. It stays alone when the two would be longer than 12 s.
    private static func joiningFragments(_ spans: [Span]) -> [Span] {
        var result: [Span] = []
        var rest = spans[...]
        func gap(_ a: Span, _ b: Span) -> Int { a.quietAfter + b.frames.lowerBound - a.frames.upperBound + b.quietBefore }
        func fits(_ a: Span, _ b: Span) -> Bool { b.frames.upperBound - a.frames.lowerBound <= maximumSpeech }
        while let span = rest.popFirst() {
            guard span.speech < fragment else { result.append(span); continue }
            let previous = result.last.flatMap { fits($0, span) ? $0 : nil }, next = rest.first.flatMap { fits(span, $0) ? $0 : nil }
            let before = previous.map { gap($0, span) }, after = next.map { gap(span, $0) }
            if let previous, let before, after == nil || before < after! - same || (before <= after! + same && previous.speech < enough) {
                result[result.count - 1] = previous.joined(with: span)
            } else if let next {
                rest[rest.startIndex] = span.joined(with: next)
            } else {
                result.append(span)
            }
        }
        return result
    }
}
