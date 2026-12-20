import Domain
import Foundation

/// A part of a recording that whisper writes in one go, in one language. Nil leaves the language to whisper.
public struct LanguageRun: Equatable, Sendable {
    public let start: TimeInterval
    public let end: TimeInterval
    public let language: String?

    public init(start: TimeInterval, end: TimeInterval, language: String?) {
        self.start = start
        self.end = end
        self.language = language
    }
}

/// The rules that give each piece of a recording its language. Pure: whisper's answers come in, a plan comes out.
public enum LanguagePlan {
    /// From this probability on, whisper's own answer is used, whichever language it is.
    static let sure = 0.9
    /// How much better another language must fit an unsure piece. Related languages fit nearly as well: Hindi written as
    /// Tamil scored 0.95 and as Hindi 0.94, but Telugu 0.94 and as Tamil 0.82.
    static let margin = 0.05

    /// The Indian languages whisper mixes up with each other. English is compared too: their speakers use it all the time.
    private static let indian: Set = ["hi", "ta", "te", "kn", "ml", "mr", "gu", "bn", "pa", "ur", "as", "ne", "sa", "sd", "si"]
    /// What whisper says for a language that is close to one the user speaks.
    private static let relatives = ["ur": ["hi"], "ne": ["hi"], "mr": ["hi"], "pa": ["hi"], "kn": ["te", "ta"], "ml": ["ta", "te"]]

    /// The languages that "whisper heard `code`" can mean: the language itself when the user speaks it, or else its close
    /// relatives among the user's languages. Empty when there are none.
    private static func meant(by code: String, spoken: [String]) -> [String] {
        spoken.contains(code) ? [code] : (relatives[code] ?? []).filter(spoken.contains)
    }

    /// Whisper's answer when it needs no comparison. Spoken Urdu and Hindi are one language to whisper, so it can be sure of
    /// the one the user does not speak.
    private static func settled(_ heard: WhisperLanguageDetector.Detection, spoken: [String]) -> String? {
        guard heard.probability < sure, !spoken.isEmpty else { return heard.code == "ur" ? meant(by: "ur", spoken: spoken).first ?? "ur" : heard.code }
        return Set(spoken).count > 1 ? nil : spoken[0]
    }

    static func needsComparison(heard: WhisperLanguageDetector.Detection, spoken: [String]) -> Bool {
        settled(heard, spoken: spoken) == nil
    }

    /// The languages to write an unsure piece in. `first` is what whisper heard; when that fits well, `others` are not needed.
    static func comparison(heard: WhisperLanguageDetector.Detection, spoken: [String]) -> (first: [String], others: [String]) {
        let first = meant(by: heard.code, spoken: spoken)
        let near = indian.contains(heard.code) ? spoken.filter(indian.contains) : []
        let all = near.isEmpty ? spoken : spoken.filter { near.contains($0) || $0 == "en" }
        return (first, all.filter { !first.contains($0) })
    }

    /// No other language can beat this score by the margin.
    static func isEnough(_ score: Double?) -> Bool { (score ?? 0) >= 1 - margin }

    /// The language of a piece. `scores` has, for an unsure piece, the score of each language it was written in; one in which
    /// whisper wrote no words is missing. Nil when there are no words in any of them: the piece says nothing.
    static func choose(heard: WhisperLanguageDetector.Detection, spoken: [String], scores: [String: Double]) -> String? {
        if let settled = settled(heard, spoken: spoken) { return settled }
        func best(_ languages: [String]) -> String? { languages.filter { scores[$0] != nil }.max { scores[$0]! < scores[$1]! } }
        guard let winner = best(spoken) else { return nil }
        let meant = meant(by: heard.code, spoken: spoken)
        guard let expected = best(meant) ?? meant.first else { return winner }
        return scores[winner]! - (scores[expected] ?? 0) >= margin - 1e-9 ? winner : expected
    }

    /// The pieces to compare, each on its own: Hindi and Telugu in turn can both be heard as Hindi, and together one of them
    /// would win for both. Steady noise is left out: whisper invents text for it in every language, with any probability
    /// ("* Musik *" 0.98).
    static func unsure(pieces: [SpeechPiece], heard: [WhisperLanguageDetector.Detection?], spoken: [String]) -> [Int] {
        pieces.indices.filter { index in pieces[index].speech >= 0.5 && heard[index].map { needsComparison(heard: $0, spoken: spoken) } == true }
    }

    /// Whisper can be sure of a language for a sound that is no speech. One such piece between two in another language has
    /// no say, so it cannot cut a recording in two.
    static func withoutNoise(_ languages: [String?], pieces: [SpeechPiece]) -> [String?] {
        languages.indices.map { index in
            guard index > 0, index < languages.count - 1, pieces[index].speech < 0.3,
                  let before = languages[index - 1], before == languages[index + 1] else { return languages[index] }
            return languages[index] == before ? before : nil
        }
    }

    /// How sure whisper was of what it wrote, from the file `-ojf` makes: the geometric mean of the probabilities, less for
    /// speech without text. `voices` is where somebody talks, in the time of that file. Nil when it wrote no words: nothing,
    /// a note such as "* Musik *" (which it gives a high probability), a subtitle credit, or one syllable in a loop.
    static func score(ofFullJSON data: Data, voices: [Range<TimeInterval>] = []) throws -> Double? {
        struct Reply: Decodable {
            struct Line: Decodable { let text: String?; let offsets: Offsets?; let tokens: [Token]? }
            struct Offsets: Decodable { let from: Double; let to: Double }
            struct Token: Decodable { let text: String; let p: Double }
            let transcription: [Line]
        }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data.repairedUTF8) else { throw LocalTranscriptionError.malformedTranscript }
        let lines = reply.transcription.filter { !TranscriptSegment(startTime: 0, endTime: 0, text: $0.text ?? "").isStockPhrase }
        let tokens = lines.flatMap { $0.tokens ?? [] }.filter { !$0.text.hasPrefix("[_") }
        let words = tokens.map(\.text).joined()
            .replacingOccurrences(of: #"\[[^\]]*\]|\([^)]*\)|\*[^*]*\*|♪[^♪]*♪?"#, with: "", options: .regularExpression)
        guard words.contains(where: \.isLetter) else { return nil }
        // Scripts that whisper spells byte by byte repeat tokens a lot (half a minute of Telugu: 1 in 6 is new), a loop far more.
        if tokens.count >= 40, Set(tokens.map(\.text)).count * 10 < tokens.count { return nil }
        let mean = exp(tokens.reduce(0) { $0 + log(max($1.p, 1e-6)) } / Double(tokens.count))
        // whisper is surest of a transcript that leaves the other language out. Its times are rough, so an utterance with
        // text over half of it has its text.
        let written = lines.compactMap(\.offsets).map { ($0.from / 1000, $0.to / 1000) }
        let spoken = voices.reduce(0) { $0 + $1.upperBound - $1.lowerBound }
        guard !written.isEmpty, spoken > 0 else { return mean }
        // A few words for a long sound are invented: "Thank you." for 12 s of a tune. Slow speech has five letters a second.
        guard Double(words.unicodeScalars.filter { $0.properties.isAlphabetic }.count) >= spoken else { return nil }
        let covered = voices.reduce(0) { sum, voice in
            let length = voice.upperBound - voice.lowerBound
            let text = written.reduce(0) { $0 + max(0, min($1.1, voice.upperBound) - max($1.0, voice.lowerBound)) }
            return sum + min(length, text * 2)
        }
        return mean * covered / spoken
    }

    /// Neighbours with the same language become one run. A piece without a language goes with the one before it, or the one
    /// after it at the start. One language in all pieces is one run from `start` to `end`.
    static func runs(pieces: [SpeechPiece], languages: [String?], from start: TimeInterval, to end: TimeInterval) -> [LanguageRun] {
        var runs: [LanguageRun] = []
        var current = languages.compactMap { $0 }.first
        for (piece, language) in zip(pieces, languages) {
            let language = language ?? current
            if let last = runs.last, last.language == language {
                runs[runs.count - 1] = LanguageRun(start: last.start, end: piece.end, language: language)
            } else {
                runs.append(LanguageRun(start: piece.start, end: piece.end, language: language))
            }
            current = language
        }
        guard runs.count > 1 else { return [LanguageRun(start: start, end: end, language: current)] }
        // Digital silence between runs holds no speech, but a word must not start at the first sample of a file.
        return runs.indices.map { index in
            let before = index == 0 ? runs[index].start - start : (runs[index].start - runs[index - 1].end) / 2
            let after = index == runs.count - 1 ? end - runs[index].end : (runs[index + 1].start - runs[index].end) / 2
            return LanguageRun(start: runs[index].start - min(0.5, before), end: runs[index].end + min(0.5, after), language: runs[index].language)
        }
    }
}

extension Data {
    /// whisper.cpp writes a letter that is split over two tokens or lines as broken UTF-8, which no JSON reader accepts.
    var repairedUTF8: Data { Data(String(decoding: self, as: UTF8.self).utf8) }
}
