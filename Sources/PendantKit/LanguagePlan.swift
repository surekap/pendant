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

    static func needsComparison(heard: WhisperLanguageDetector.Detection, spoken: [String]) -> Bool {
        heard.probability < sure && Set(spoken).count > 1
    }

    /// The language of a piece. `scores` has, for an unsure piece, the score of each of the user's languages; one in which
    /// whisper wrote no words is missing. Nil when there are no words in any of them: the piece says nothing.
    static func choose(heard: WhisperLanguageDetector.Detection, spoken: [String], scores: [String: Double]) -> String? {
        guard heard.probability < sure, !spoken.isEmpty else { return heard.code }
        guard needsComparison(heard: heard, spoken: spoken) else { return spoken[0] }
        guard let best = spoken.filter({ scores[$0] != nil }).max(by: { scores[$0]! < scores[$1]! }) else { return nil }
        guard spoken.contains(heard.code) else { return best }
        return scores[best]! - (scores[heard.code] ?? 0) >= margin - 1e-9 ? best : heard.code
    }

    /// How sure whisper was of what it wrote: the geometric mean of the probabilities in the file `-ojf` makes. Nil when it
    /// wrote no words: nothing, a note such as "* Musik *" (which it gives a high probability), or one syllable in a loop.
    static func score(ofFullJSON data: Data) throws -> Double? {
        struct Reply: Decodable {
            struct Line: Decodable { let tokens: [Token]? }
            struct Token: Decodable { let text: String; let p: Double }
            let transcription: [Line]
        }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data.repairedUTF8) else { throw LocalTranscriptionError.malformedTranscript }
        let tokens = reply.transcription.flatMap { $0.tokens ?? [] }.filter { !$0.text.hasPrefix("[_") }
        let words = tokens.map(\.text).joined()
            .replacingOccurrences(of: #"\[[^\]]*\]|\([^)]*\)|\*[^*]*\*|♪[^♪]*♪?"#, with: "", options: .regularExpression)
        guard words.contains(where: \.isLetter) else { return nil }
        // Scripts that whisper spells byte by byte repeat tokens a lot (half a minute of Telugu: 1 in 6 is new), a loop far more.
        if tokens.count >= 40, Set(tokens.map(\.text)).count * 10 < tokens.count { return nil }
        return exp(tokens.reduce(0) { $0 + log(max($1.p, 1e-6)) } / Double(tokens.count))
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
