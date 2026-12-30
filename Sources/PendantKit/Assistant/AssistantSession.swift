import Foundation

/// Which company answers.
public enum AssistantProvider: String, Codable, CaseIterable, Sendable {
    case chatGPT, claude
    public var name: String { self == .chatGPT ? "ChatGPT" : "Claude" }
    public var company: String { self == .chatGPT ? "OpenAI" : "Anthropic" }
}

/// Questions and answers that belong together. This is what the iPhone keeps. It does not have the results of the tools, and
/// not what the service wants back (`AssistantItem.replay`).
public struct AssistantSession: Codable, Equatable, Identifiable, Sendable {
    /// `glasses`: spoken through a headset, such as the glasses. `action`: a start from outside the app, with the microphone of the iPhone.
    public enum Start: String, Codable, Sendable { case typed, spoken, glasses, action }

    public struct Tool: Codable, Equatable, Sendable {
        public var name: String
        public var arguments: String
        public init(name: String, arguments: String) { (self.name, self.arguments) = (name, arguments) }
    }

    /// A call that can change something, and that went to a server after the yes of the person.
    public struct Action: Codable, Equatable, Identifiable, Sendable {
        public enum State: String, Codable, Sendable { case unknown, answered, notDone }
        public var id: UUID
        /// For the person: the server and the tool.
        public var name: String
        /// The name that this app gave the tool. It has no words of the server's title.
        public var tool: String
        public var arguments: String
        /// Unknown until the server answered: also when the app ends in between.
        public var state = State.unknown
        public init(id: UUID = UUID(), name: String, tool: String, arguments: String) { (self.id, self.name, self.tool, self.arguments) = (id, name, tool, arguments) }
    }

    /// A piece of a recording that went to the service. Its text is not kept here.
    public struct Source: Codable, Equatable, Sendable {
        /// Of the recording, or the name of a draft or the live text.
        public var id: String
        public var title: String
        public var start: Date
        public var end: Date
        public var isDraft: Bool
        /// Of the text of the Mac that went out. It tells if some of these words are gone now.
        public var digest: String?
        public init(id: String, title: String, start: Date, end: Date, isDraft: Bool, digest: String? = nil) { (self.id, self.title, self.start, self.end, self.isDraft, self.digest) = (id, title, start, end, isDraft, digest) }
    }

    public struct Turn: Codable, Equatable, Identifiable, Sendable {
        public var id: UUID
        public var asked: Date
        public var question: String
        public var start: Start
        /// The names of JPEG files next to the session.
        public var pictures: [String] = []
        public var answer = ""
        public var tools: [Tool] = []
        public var ended: Date?
        /// Why the answer is not complete: `AssistantProblem.kind`, or `AssistantEnd`.
        public var problem: String?
        /// The answer had a draft or live text to work with.
        public var usedDraft = false
        /// Nil: none, or from a version that did not look in recordings.
        public var sources: [Source]?
        /// Nil: none.
        public var actions: [Action]?
        /// What the AI did not read of a recording that it began to read, for the person. Nil: nothing.
        public var unread: [String]?
        /// These may not happen two times.
        public var sent: [Action] { (actions ?? []).filter { $0.state != .notDone } }

        public init(id: UUID = UUID(), asked: Date, question: String, start: Start) { (self.id, self.asked, self.question, self.start) = (id, asked, question, start) }
    }

    public var id: UUID
    public var provider: AssistantProvider
    public var model: String
    public var turns: [Turn]

    public init(id: UUID = UUID(), provider: AssistantProvider, model: String, turns: [Turn] = []) { (self.id, self.provider, self.model, self.turns) = (id, provider, model, turns) }

    public var start: Date { turns.first?.asked ?? .distantPast }
    public var end: Date { turns.last.map { $0.ended ?? $0.asked } ?? .distantPast }

    /// All pieces of recordings that are in its history.
    public var sources: [Source] { turns.flatMap { $0.sources ?? [] } }

    /// The first question, short.
    public var title: String {
        let words = (turns.first?.question ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return words.isEmpty ? "Question" : words.count > 60 ? words.prefix(59).trimmingCharacters(in: .whitespaces) + "…" : words
    }
}

extension AssistantSession {
    /// The name in the tag of the row on the Mac.
    public static let device = "Assistant"

    /// For the Mac, one time, after the session is closed: a part never changes. Nil without a question.
    public func part() -> SoundPart? {
        guard let first = turns.first else { return nil }
        let lines = turns.flatMap { turn -> [SoundPart.SessionText.Line] in
            // The Mac draws nothing.
            var answer = Diagram.asText(turn.answer)
            if turn.problem != nil { answer += (answer.isEmpty ? "" : "\n") + "(Not complete.)" }
            if turn.usedDraft { answer += "\n(From a draft.)" }
            return [.init(isQuestion: true, text: turn.question, at: turn.asked), .init(isQuestion: false, text: answer, at: turn.ended ?? turn.asked)]
        }.filter { !$0.text.isEmpty }
        var header = SoundPart.Header(recording: id, number: 0, start: SoundTime(wall: first.asked), samples: 0, inputRate: 0, latency: 0, end: .complete)
        (header.device, header.session) = (.init(name: Self.device), .init(title: title, service: provider.name, lines: lines))
        return SoundPart(header: header, packets: [])
    }
}
