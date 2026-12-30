import Foundation

/// Cuts a text that still comes into sentences, so that the speech can begin before the answer is complete. It also takes
/// away the marks of Markdown and the addresses: nobody wants to hear them.
public struct SentenceCutter {
    /// A shorter piece waits for the next one: "No." alone sounds cut off, and "Dr." is no sentence.
    static let shortest = 12
    /// Without an end of a sentence, the speech does not wait for ever.
    static let longest = 240
    private var rest = ""

    public init() {}

    public mutating func take(_ text: String) -> [String] {
        rest += text
        var all: [String] = []
        while let end = cut() {
            let piece = Self.spoken(String(rest[..<end]))
            rest = String(rest[end...])
            if !piece.isEmpty { all.append(piece) }
        }
        return all
    }

    public mutating func end() -> [String] {
        defer { rest = "" }
        let piece = Self.spoken(rest)
        return piece.isEmpty ? [] : [piece]
    }

    private func cut() -> String.Index? {
        var length = 0, lastSpace: String.Index?, index = rest.startIndex
        while index < rest.endIndex {
            let character = rest[index], next = rest.index(after: index)
            length += 1
            if character == "\n", length > 1 { return next }
            // The next character must be there: "3." can become "3.5".
            if ".!?…।".contains(character), length >= Self.shortest, next < rest.endIndex, rest[next].isWhitespace { return next }
            if character == " " { lastSpace = next }
            if length >= Self.longest, let lastSpace { return lastSpace }
            index = next
        }
        return nil
    }

    static func spoken(_ text: String) -> String {
        var text = AnswerLinks(text, isSpoken: true).text
        for (pattern, new) in [(#"\[([^\]]*)\]\([^)]*\)"#, "$1"), (#"https?://\S+|\bwww\.\S+"#, ""), (#"\s*\((?:[\w-]+\.)+[a-z]{2,}\)"#, ""), (#"(?m)^\s*(#{1,6}|[-*•]|>)\s+"#, ""), (#"[*`]+|__"#, ""), (#"\s+"#, " "), (#" ([.,;:!?])"#, "$1")] {
            text = text.replacingOccurrences(of: pattern, with: new, options: .regularExpression)
        }
        return text.trimmingCharacters(in: .whitespaces)
    }
}
