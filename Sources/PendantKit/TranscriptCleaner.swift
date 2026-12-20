import Domain
import Foundation

/// Rewrites a transcript as clean, readable text with the summary provider: proper sentences and paragraphs,
/// filler removed, clear mis-hearings fixed. The transcript itself is never changed.
public struct TranscriptCleaner {
    private let backend: any SummaryBackend

    public init(backend: any SummaryBackend) {
        self.backend = backend
    }

    /// Long transcripts go in pieces so each reply fits.
    static let maximumPieceCharacters = 12_000

    // The turns travel in "summary" because every backend already returns that key: the codex CLI is run with a
    // schema that requires it, and the HTTP backend asks for a JSON object.
    private static let basePrompt = """
    You turn the transcript of a spoken conversation into clean, readable written text. Each transcript line looks like "[14:32] Speaker 1: text", where [14:32] is the 24-hour time of day the line starts (the speaker part may be missing). Reply with only a JSON object, no prose, no markdown fence, matching exactly this shape:
    {"notesLabel": string, "notes": [string], "summary": string}
    "summary" is the rewritten conversation as turns, separated by a blank line (\n\n). Start each turn with the time of day of its first line as HH:mm (24-hour, as in the input), then the speaker's name and a colon, then the text, for example "14:32 Erik: Är det allergi eller något?". Join the fragmented lines of one person into whole turns; when the same person goes on after a short remark from someone else, start a new turn. If the speaker is not known, leave out the name.
    Write correct, natural language in the same language as the transcript, with proper sentences and punctuation. Remove filler words, false starts and stutters, and fix words that are clearly mis-heard when the context makes the right word obvious. Keep the meaning, the order, and every name, number and fact. Do not summarize, shorten or add anything the speakers did not say. Where something is unintelligible, write [otydligt] (in the transcript's language) instead of guessing. Speech-to-text also produces repeated filler, stock phrases or lyrics from noise and music: leave those out. If a stretch is clearly not part of the conversation (someone testing the recorder, for instance), leave it out and put one bracketed line in its place, such as "[16:32–16:41: Erik testar inspelningen. Utelämnat.]", written in the transcript's language.
    "notes" are short sentences saying what you fixed or were unsure about (for example a mis-heard name you corrected, or how a name is spelled); use one spelling for each name. "notesLabel" is the word for "Notes" in the transcript's language, for example "Anmärkningar". Leave "notes" empty when there is nothing to say.
    """

    static func systemPrompt(languages: [String], notes: String?) -> String {
        var prompt = basePrompt
        if let spoken = SpokenLanguages.prompt(languages) {
            prompt += "\n\(spoken) " + (languages.count == 1 ? "Write the clean text in correct \(SpokenLanguages.name(languages[0]))."
                : "Write every turn in the language it was spoken in, and do not translate. Write the notes in \(SpokenLanguages.name(languages[0])).")
        }
        if let notes = notes?.trimmingCharacters(in: .whitespacesAndNewlines), !notes.isEmpty {
            prompt += "\nThe user wrote these notes about the recording. Treat them as correct, and use them to settle who is speaking and how names are spelled:\n\"\"\"\n\(notes)\n\"\"\""
        }
        return prompt
    }

    /// What one reply holds: the turns, and the notes the model wrote about them.
    struct Piece: Equatable {
        var notesLabel: String?
        var notes: [String] = []
        var turns: String
    }

    /// The clean text of `transcript` (lines from `MeetingSummarizer.transcriptText`), piece by piece, laid out as
    /// notes, a rule, then the turns. `onPiece` reports, on the main actor, how many pieces are done out of the total.
    public func clean(
        transcript: String, languages: [String], notes: String?, onPiece: @MainActor (Int, Int) -> Void = { _, _ in }
    ) async throws -> (text: String, disposition: String) {
        // The clean text is as long as its input, so a small-window backend gets half its limit for the input.
        let pieces = MeetingSummarizer.chunks(of: transcript, limit: min(Self.maximumPieceCharacters, backend.maximumInputCharacters / 2))
        let system = Self.systemPrompt(languages: languages, notes: notes)
        var replies: [Piece] = []
        var disposition = ""
        for (index, piece) in pieces.enumerated() {
            let completion = try await backend.complete(system: system, transcript: piece)
            replies.append(Self.parse(completion.text))
            disposition = completion.disposition
            await onPiece(index + 1, pieces.count) // on the main actor: the callback updates what the screen shows
        }
        return (Self.assemble(replies), disposition)
    }

    /// The notes, a rule, then every piece's turns in order. Without notes it is just the turns.
    static func assemble(_ pieces: [Piece]) -> String {
        let turns = pieces.map(\.turns).filter { !$0.isEmpty }.joined(separator: "\n\n")
        let notes = pieces.flatMap(\.notes).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let label = pieces.compactMap(\.notesLabel).first { !$0.isEmpty } ?? "Notes"
        return notes.isEmpty ? turns : "\(label): " + notes.joined(separator: " ") + "\n\n---\n\n" + turns
    }

    /// The reply's fields, or the whole reply as the turns when it is not the JSON asked for.
    static func parse(_ raw: String) -> Piece {
        // Small models send a list as one string, or the turns as a list; accept both.
        struct Texts: Decodable {
            let items: [String]
            init(from decoder: Decoder) throws {
                let c = try decoder.singleValueContainer()
                if let list = try? c.decode([String].self) { items = list } else { items = [try c.decode(String.self)] }
            }
        }
        struct Reply: Decodable {
            let notesLabel: String?
            let notes: Texts?
            let summary: Texts?
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let open = trimmed.firstIndex(of: "{"), let close = trimmed.lastIndex(of: "}"), open < close,
              let reply = try? JSONDecoder().decode(Reply.self, from: Data(trimmed[open...close].utf8)),
              let turns = reply.summary?.items.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines), !turns.isEmpty
        else { return Piece(turns: trimmed) }
        return Piece(notesLabel: reply.notesLabel, notes: reply.notes?.items.filter { !$0.isEmpty } ?? [], turns: turns)
    }
}
