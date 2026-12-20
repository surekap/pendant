import Domain
import Foundation

/// Owns the summarization prompt and response parsing so `SummaryBackend`
/// implementations stay dumb transports.
public struct MeetingSummarizer {
    private let backend: any SummaryBackend

    public init(backend: any SummaryBackend) {
        self.backend = backend
    }

    /// Longer transcripts are summarized in parts and the parts merged, so a long day of wear does not overflow a
    /// small model's context.
    static let maximumSinglePassCharacters = 40_000

    /// A clip shorter than this has nothing to title or summarize; the app would only invent something.
    public static let minimumWords = 20

    /// Whether the visible text of a recording has at least `minimumWords` words, over all segments together.
    /// Words are found with Foundation's word rules, so a script written without spaces (Japanese, Chinese) is
    /// not counted as one word per sentence. The count does not depend on the language of the Mac.
    public static func isWorthSummarizing(_ segments: [TranscriptSegment]) -> Bool {
        var count = 0
        for segment in segments {
            segment.text.enumerateSubstrings(in: segment.text.startIndex..., options: .byWords) { _, _, _, stop in
                count += 1
                if count >= minimumWords { stop = true }
            }
            if count >= minimumWords { return true }
        }
        return false
    }

    private static let basePrompt = """
    You summarize meeting and conversation transcripts. Each transcript line looks like "[14:32] Speaker 1: text", where [14:32] is the 24-hour time of day the line starts (the speaker part may be missing). Reply with only a JSON object, no prose, no markdown fence, matching exactly this shape:
    {"title": string, "summary": string, "decisions": [string], "actionItems": [{"text": string, "owner": string or null, "at": string or null}], "openQuestions": [string]}
    "title" is a short descriptive title for the recording. "summary" is a few sentences.
    "decisions" are things the speakers explicitly agreed or settled, not things only proposed or discussed. Say who decided when it is clear. "actionItems" are things someone committed to do or was asked to do; "text" says what, "owner" is who is responsible or null if unclear, "at" is the time stamp of the line where it was said, copied without brackets. "openQuestions" are questions or issues raised and left unresolved.
    A speaker label may already be replaced by a real name in the transcript; use the name, not the label, in "owner".
    Use empty arrays when there is nothing to put in them. Never invent a decision, action item, name or date.
    Do not assume the gender of anyone speaking or mentioned unless the transcript says it; otherwise use neutral wording (in Swedish, "personen" or "den som talar" rather than "hon" or "han").
    Speech-to-text often produces repeated filler, stock phrases, or sung lyrics from silence, noise, or music. If most of the transcript is like that rather than real speech, say so in one sentence in "summary", leave the arrays empty, and do not invent a topic or quote the filler.
    """

    private static let mergeNote = """
    The input is not a transcript. It is the notes on consecutive parts of one long recording, in order. Merge them into one summary of the whole recording in the same shape: join and deduplicate decisions, action items and open questions (drop an open question a later part resolved), and write one title and one summary. Keep what matters for the recording as a whole and drop the minor points. The summary covers the whole recording in a few sentences, it is not the parts one after another.
    """

    /// `languages` are the codes of the languages in the transcript (e.g. "sv"), the one with the most speech first: the
    /// summary is written in that one. Empty for recordings transcribed before language tracking existed.
    /// `notes` are the user's own notes on the recording (who is speaking, spellings, corrections); they are
    /// taken as true where they disagree with a guess from the transcript.
    /// `recordedOn` lets the model turn "next Friday" into a date.
    static func systemPrompt(languages: [String], notes: String? = nil, recordedOn: Date? = nil, merging: Bool = false) -> String {
        let fields = "\"title\", \"summary\", \"decisions\", \"actionItems\", and \"openQuestions\""
        let directive = SpokenLanguages.prompt(languages)
            .map { "\($0) Write \(fields) in \(SpokenLanguages.name(languages[0]))." }
            ?? "Write \(fields) in the same language as the transcript."
        var prompt = basePrompt + "\n" + directive
        if let recordedOn {
            prompt += "\nThe recording was made on \(recordedOn.formatted(.iso8601.year().month().day()))."
        }
        if merging { prompt += "\n" + mergeNote }
        if let notes = notes?.trimmingCharacters(in: .whitespacesAndNewlines), !notes.isEmpty {
            prompt += "\nThe user wrote these notes about the recording. Treat them as correct, and use them to settle who is speaking and how names are spelled:\n\"\"\"\n\(notes)\n\"\"\""
        }
        return prompt
    }

    /// One line per segment, "[mm:ss] Speaker 1: text", so the model can place decisions and owners.
    /// `names` swaps a label for the name the user (or an earlier summary) gave it.
    /// `clock` gives each line's time stamp text (the time of day, "14:32"); by default the minutes and seconds into the audio.
    public static func transcriptText(
        _ segments: [TranscriptSegment], names: [String: String] = [:], clock: ((TimeInterval) -> String)? = nil
    ) -> String {
        segments.map { segment in
            let seconds = Int(segment.startTime)
            let stamp = "[" + (clock?(segment.startTime) ?? String(format: "%02d:%02d", seconds / 60, seconds % 60)) + "]"
            return segment.speaker.map { "\(stamp) \(names[$0] ?? $0): \(segment.text)" } ?? "\(stamp) \(segment.text)"
        }.joined(separator: "\n")
    }

    /// Splits at line boundaries into pieces of at most `limit` characters (a single longer line stays whole).
    static func chunks(of transcript: String, limit: Int) -> [String] {
        var result: [String] = []
        var current = ""
        for line in transcript.split(separator: "\n", omittingEmptySubsequences: false) {
            if !current.isEmpty, current.count + line.count + 1 > limit {
                result.append(current)
                current = ""
            }
            current += (current.isEmpty ? "" : "\n") + line
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    public func summarize(transcript: String, languages: [String] = [], notes: String? = nil, recordedOn: Date? = nil) async throws -> (summary: RecordingSummary, disposition: String) {
        let system = Self.systemPrompt(languages: languages, notes: notes, recordedOn: recordedOn)
        let limit = min(Self.maximumSinglePassCharacters, backend.maximumInputCharacters)
        let parts = Self.chunks(of: transcript, limit: limit)
        guard parts.count > 1 else {
            let completion = try await backend.completeSummary(system: system, transcript: transcript)
            return (try Self.parse(completion.text), completion.disposition)
        }
        var partials: [String] = []
        for (index, part) in parts.enumerated() {
            let completion = try await backend.completeSummary(system: system, transcript: part)
            partials.append("Part \(index + 1) of \(parts.count):\n\(Self.notes(try Self.parse(completion.text)))")
        }
        let mergeSystem = Self.systemPrompt(languages: languages, notes: notes, recordedOn: recordedOn, merging: true)
        // Merge in groups that fit the backend, and the merged groups again, until one call can take what is left.
        // When groups cannot get smaller (each part alone fills one), the last call takes them all.
        while true {
            let groups = Self.groups(of: partials, limit: limit)
            if groups.count == 1 || groups.count == partials.count {
                let merged = try await backend.completeSummary(system: mergeSystem, transcript: partials.joined(separator: "\n\n"))
                return (try Self.parse(merged.text), merged.disposition)
            }
            var next: [String] = []
            for (index, group) in groups.enumerated() {
                let merged = try await backend.completeSummary(system: mergeSystem, transcript: group.joined(separator: "\n\n"))
                next.append("Part \(index + 1) of \(groups.count):\n\(Self.notes(try Self.parse(merged.text)))")
            }
            partials = next
        }
    }

    /// A part's summary as plain notes for the merge step. Small models merge prose better than JSON, and it is shorter.
    static func notes(_ summary: RecordingSummary) -> String {
        func list(_ heading: String, _ items: [String]) -> String { items.isEmpty ? "" : "\n\(heading):\n" + items.map { "- \($0)" }.joined(separator: "\n") }
        let actions = summary.actionItems.map { item in
            [item.text, item.owner.map { "owner: \($0)" }, item.at.map { "at \($0)" }].compactMap { $0 }.joined(separator: ", ")
        }
        return "Summary: \(summary.summary)" + list("Decisions", summary.decisions) + list("Action items", actions) + list("Open questions", summary.openQuestions)
    }

    /// A reply that is JSON-looking but unreadable is an error, not a summary: saving it would show the raw JSON as the text.
    static func parse(_ text: String) throws -> RecordingSummary {
        let summary = RecordingSummary.parse(text)
        if summary.summary.hasPrefix("{") || summary.summary.hasPrefix("```") { throw SummaryBackendError.malformedOutput }
        return summary
    }

    /// Consecutive items packed into groups of at most `limit` characters (an item longer than that is a group alone).
    static func groups(of items: [String], limit: Int) -> [[String]] {
        var result: [[String]] = []
        var size = 0
        for item in items {
            if let last = result.last, size + item.count + 2 <= limit {
                result[result.count - 1] = last + [item]
                size += item.count + 2
            } else {
                result.append([item])
                size = item.count
            }
        }
        return result
    }
}
