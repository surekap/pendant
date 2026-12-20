import Domain
import Foundation

/// Translates a transcript into English with the summary provider, line by line, keeping every line's
/// timestamps. Whisper stays in charge of the original-language transcript; this only adds an English view.
public struct TranscriptTranslator {
    private let backend: any SummaryBackend

    public init(backend: any SummaryBackend) {
        self.backend = backend
    }

    private static let basePrompt = """
    You translate the transcript of a spoken conversation into English. Each input line is "[number] text". Reply with only a JSON object, no prose, no markdown fence, matching exactly this shape:
    {"lines": [{"n": number, "text": string}]}
    Give one entry for every input line, with the same number. Never merge, split, skip or add lines. Keep names, numbers and technical terms as they are, and copy a line that is already English. The text is speech-to-text, so it may contain mistakes; translate what was said, do not guess what was meant.
    """

    /// `languages` are those of the transcript, the one with the most speech first.
    static func systemPrompt(languages: [String]) -> String {
        SpokenLanguages.prompt(languages).map { basePrompt + "\n" + $0 } ?? basePrompt
    }

    /// Consecutive ranges of segments small enough for one request.
    public static func chunks(of segments: [TranscriptSegment], maximumCharacters: Int = 6_000) -> [Range<Int>] {
        ConversationSplitter.chunks(of: segments.map(\.text), maximumCharacters: maximumCharacters, overlap: 0)
    }

    /// Translates one range. Lines the reply leaves out are simply absent from the result.
    public func translate(
        _ segments: [TranscriptSegment], in range: Range<Int>, languages: [String]
    ) async throws -> (texts: [Int: String], disposition: String) {
        let lines = range.map { "[\($0)] \(segments[$0].text.replacingOccurrences(of: "\n", with: " "))" }
        let completion = try await backend.complete(system: Self.systemPrompt(languages: languages), transcript: lines.joined(separator: "\n"))
        let wanted = Set(range)
        return (Self.parse(completion.text).filter { wanted.contains($0.key) }, completion.disposition)
    }

    /// The English transcript: each original line's timing with its translation, or its own text where the
    /// provider left a line out. `missing` counts those that are not English already, so the caller can say the result is
    /// incomplete.
    public static func assemble(original: [TranscriptSegment], translations: [Int: String]) -> (segments: [TranscriptSegment], missing: Int) {
        var missing = 0
        let segments = original.enumerated().map { index, segment -> TranscriptSegment in
            guard let text = translations[index]?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
                if segment.language != "en" { missing += 1 }
                return segment
            }
            return TranscriptSegment(id: segment.id, startTime: segment.startTime, endTime: segment.endTime, text: text, speaker: segment.speaker, language: "en")
        }
        return (segments, missing)
    }

    static func parse(_ raw: String) -> [Int: String] {
        struct Reply: Decodable {
            struct Line: Decodable { let n: Int; let text: String }
            let lines: [Line]?
        }
        guard let open = raw.firstIndex(of: "{"), let close = raw.lastIndex(of: "}"), open < close,
              let reply = try? JSONDecoder().decode(Reply.self, from: Data(raw[open...close].utf8)) else { return [:] }
        return Dictionary(reply.lines?.map { ($0.n, $0.text) } ?? [], uniquingKeysWith: { first, _ in first })
    }
}
