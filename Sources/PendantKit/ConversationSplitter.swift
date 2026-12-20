import Domain
import Foundation

/// A proposed place to start a new conversation: the line it would start at, and a title for the new part.
public struct ConversationSuggestion: Identifiable, Equatable, Sendable {
    public let segmentIndex: Int
    /// Where that line starts, in transcript seconds.
    public let time: TimeInterval
    public let title: String?
    public let lineBefore: String
    public let lineAfter: String
    public var id: Int { segmentIndex }
}

/// Asks the summary provider where one conversation ends and the next begins in a long transcript.
/// It only proposes; nothing is cut until the user accepts.
public struct ConversationSplitter {
    private let backend: any SummaryBackend
    private let maximumChunkCharacters: Int
    private let overlapLines: Int
    private let minimumGapSeconds: TimeInterval

    public init(
        backend: any SummaryBackend,
        maximumChunkCharacters: Int = 40_000,
        overlapLines: Int = 20,
        minimumGapSeconds: TimeInterval = 60
    ) {
        self.backend = backend
        self.maximumChunkCharacters = maximumChunkCharacters
        self.overlapLines = overlapLines
        self.minimumGapSeconds = minimumGapSeconds
    }

    private static let basePrompt = """
    You find where separate conversations begin inside the transcript of one long, continuous recording. The recording is a person's day: meetings, chats and talk with different people or about different subjects, with little silence between them.
    Each line is "[number] h:mm:ss text". Reply with only a JSON object, no prose, no markdown fence, matching exactly this shape:
    {"boundaries": [{"segment": number, "title": string}]}
    "segment" is the number of the first line of a NEW conversation. "title" is a short descriptive title for that new conversation.
    Be conservative: add a boundary only when the people, the place or the subject clearly change (a greeting, a goodbye, a change of topic or of who is talking). Never cut in the middle of a thought. Do not add a boundary at the very first line. If the transcript is one conversation, reply {"boundaries": []}.
    """

    static func systemPrompt(languages: [String]) -> String {
        let directive = SpokenLanguages.prompt(languages)
            .map { "\($0) Write \"title\" in \(SpokenLanguages.name(languages[0]))." }
            ?? "Write \"title\" in the same language as the transcript."
        return basePrompt + "\n" + directive
    }

    public func suggest(
        segments: [TranscriptSegment], languages: [String]
    ) async throws -> (suggestions: [ConversationSuggestion], disposition: String) {
        let lines = segments.enumerated().map { "[\($0.offset)] \(Self.clock($0.element.startTime)) \($0.element.text)" }
        var found: [Int: String?] = [:]
        var disposition = ""
        for range in Self.chunks(of: lines, maximumCharacters: maximumChunkCharacters, overlap: overlapLines) {
            let completion = try await backend.complete(
                system: Self.systemPrompt(languages: languages),
                transcript: lines[range].joined(separator: "\n")
            )
            disposition = completion.disposition
            // The first line of a chunk is not a boundary the model can judge; the overlap covers it.
            for boundary in Self.parse(completion.text) where range.contains(boundary.segment) && boundary.segment > range.lowerBound {
                found[boundary.segment] = found[boundary.segment] ?? boundary.title
            }
        }
        var suggestions: [ConversationSuggestion] = []
        for index in found.keys.sorted() where index > 0 && index < segments.count {
            let time = segments[index].startTime
            if let last = suggestions.last, time - last.time < minimumGapSeconds { continue }
            suggestions.append(ConversationSuggestion(
                segmentIndex: index, time: time, title: found[index] ?? nil,
                lineBefore: segments[index - 1].text, lineAfter: segments[index].text
            ))
        }
        return (suggestions, disposition)
    }

    /// Pulls the boundaries out of a reply, tolerating prose or a code fence around the JSON.
    static func parse(_ raw: String) -> [(segment: Int, title: String?)] {
        struct Reply: Decodable {
            struct Boundary: Decodable { let segment: Int; let title: String? }
            let boundaries: [Boundary]?
        }
        guard let open = raw.firstIndex(of: "{"), let close = raw.lastIndex(of: "}"), open < close,
              let reply = try? JSONDecoder().decode(Reply.self, from: Data(raw[open...close].utf8)) else { return [] }
        return (reply.boundaries ?? []).map { boundary in
            let title = boundary.title?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (boundary.segment, (title?.isEmpty ?? true) ? nil : title)
        }
    }

    /// Consecutive line ranges of about `maximumCharacters`, each starting `overlap` lines before the previous one ended.
    static func chunks(of lines: [String], maximumCharacters: Int, overlap: Int) -> [Range<Int>] {
        guard !lines.isEmpty else { return [] }
        var ranges: [Range<Int>] = []
        var start = 0
        while start < lines.count {
            var end = start, size = 0
            while end < lines.count, size + lines[end].count + 1 <= maximumCharacters || end == start {
                size += lines[end].count + 1
                end += 1
            }
            ranges.append(start..<end)
            if end >= lines.count { break }
            start = max(end - overlap, start + 1)
        }
        return ranges
    }

    private static func clock(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        return String(format: "%d:%02d:%02d", total / 3600, total % 3600 / 60, total % 60)
    }
}
