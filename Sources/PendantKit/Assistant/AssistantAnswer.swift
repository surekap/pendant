import Foundation

/// Takes the part for the ear out of an answer that still comes: `<spoken>…</spoken>`. The rest is only for the screen.
public struct SpokenPart: Sendable {
    public struct Piece: Equatable, Sendable { public var shown = "", spoken = "" }
    private static let begin = "<spoken>", end = "</spoken>"

    private var held = "", isInside = false, wasEmpty = true
    /// The answer has a part for the ear, and it is complete. Only the first one counts.
    public private(set) var isFound = false
    private var isFirst = true
    /// A new paragraph comes before the next text.
    private var breaks = false

    public init() {}

    /// The service goes on after a tool: this is a new paragraph, and it can have its own part for the ear.
    public mutating func pause() -> Piece {
        let piece = finish()
        (isInside, isFirst, isFound, breaks) = (false, true, false, !wasEmpty)
        return piece
    }

    public mutating func take(_ text: String) -> Piece {
        held += text
        var piece = Piece()
        while true {
            let mark = isInside ? Self.end : Self.begin
            if let place = held.range(of: mark) {
                give(String(held[..<place.lowerBound]), to: &piece)
                held = String(held[place.upperBound...])
                if isInside { (isFirst, isFound) = (false, true) }
                isInside.toggle()
                if !wasEmpty { breaks = true }
                continue
            }
            // The end of the text can be the beginning of a mark.
            let kept = (1..<mark.count).reversed().first { held.hasSuffix(mark.prefix($0)) } ?? 0
            give(String(held.dropLast(kept)), to: &piece)
            held = String(held.suffix(kept))
            return piece
        }
    }

    public mutating func finish() -> Piece {
        var piece = Piece()
        give(held, to: &piece)
        held = ""
        return piece
    }

    private mutating func give(_ text: String, to piece: inout Piece) {
        // Spaces wait for a word: at the beginning and after a mark there are none.
        let text = wasEmpty || breaks ? String(text.drop(while: \.isWhitespace)) : text
        guard !text.isEmpty else { return }
        piece.shown += (breaks ? "\n\n" : "") + text
        (breaks, wasEmpty) = (false, false)
        if isInside, isFirst { piece.spoken += text }
    }

    /// For an answer without such a part: its first sentences.
    public static func beginning(of answer: String, sentences: Int = 3) -> [String] {
        var cutter = SentenceCutter()
        let text = AnswerLinks(answer, isSpoken: true).text.split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("|") }.joined(separator: "\n")
        return Array((cutter.take(text) + cutter.end()).prefix(sentences))
    }
}

/// A written answer in blocks. It is only text: nothing in it can load, open or run something.
public enum AnswerBlock: Equatable, Sendable {
    case heading(Int, String)
    case paragraph(String)
    /// `mark`: "•", or the number with its point.
    case item(depth: Int, mark: String, String)
    case quote(String)
    case code(String)
    case table([String], [[String]])
    case line
    case diagram(Diagram)
    /// The words of a diagram that cannot be drawn.
    case list(title: String, [Diagram.Item])
    /// The data of a diagram still comes.
    case drawing

    /// `isComplete`: false while the answer still comes.
    public static func blocks(of text: String, isComplete: Bool = true) -> [AnswerBlock] {
        let pieces = AnswerPiece.all(text, isComplete: isComplete)
        return pieces.enumerated().flatMap { place, piece -> [AnswerBlock] in
            switch piece {
            case .text(var text):
                // The mark of a list or a quote with only a diagram after it.
                if place + 1 < pieces.count, let mark = text.range(of: #"(?:^|\n)[ \t]*(?:>|[-*+]|\d+[.)])[ \t]*$"#, options: .regularExpression) { text.removeSubrange(mark) }
                return written(text)
            case .code(let text, _): return [.code(text)]
            case .diagram(let source, let isClosed, _):
                guard isClosed || isComplete else { return [.drawing] }
                return switch Diagram.read(source) {
                case .drawing(let one): [.diagram(one)]
                case .list(let title, let items): [.list(title: title, items)]
                }
            }
        }
    }

    private static func written(_ text: String) -> [AnswerBlock] {
        var all: [AnswerBlock] = [], words: [String] = []
        let lines = text.components(separatedBy: "\n")
        func close() {
            if !words.isEmpty { all.append(.paragraph(words.joined(separator: "\n"))) }
            words = []
        }
        var place = 0
        while place < lines.count {
            let raw = lines[place], line = raw.trimmingCharacters(in: .whitespaces)
            place += 1
            if line.isEmpty { close() } else if let level = heading(line) {
                close()
                all.append(.heading(level, line.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces)))
            } else if ["---", "***", "___"].contains(line) {
                close()
                all.append(.line)
            } else if line.hasPrefix("|"), place < lines.count, isRuler(lines[place]) {
                close()
                let head = cells(line)
                place += 1
                var rows: [[String]] = []
                while place < lines.count, lines[place].trimmingCharacters(in: .whitespaces).hasPrefix("|") {
                    let row = cells(lines[place])
                    // Every row has as many cells as the head.
                    rows.append((0..<head.count).map { $0 < row.count ? row[$0] : "" })
                    place += 1
                }
                all.append(.table(head, rows))
            } else if let (mark, text) = item(line) {
                close()
                let spaces = raw.prefix { $0 == " " || $0 == "\t" }.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }
                all.append(.item(depth: min(3, spaces / 2), mark: mark, text))
            } else if line.hasPrefix(">") {
                close()
                all.append(.quote(line.drop { $0 == ">" }.trimmingCharacters(in: .whitespaces)))
            } else if words.isEmpty, raw.hasPrefix("  "), case .item(let depth, let mark, let text)? = all.last {
                all[all.count - 1] = .item(depth: depth, mark: mark, text + "\n" + line)
            } else { words.append(line) }
        }
        close()
        return all
    }

    private static func heading(_ line: String) -> Int? {
        let level = line.prefix { $0 == "#" }.count
        return (1...6).contains(level) && line.dropFirst(level).hasPrefix(" ") ? level : nil
    }

    private static func item(_ line: String) -> (String, String)? {
        for mark in ["- ", "* ", "• ", "+ "] where line.hasPrefix(mark) { return ("•", String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)) }
        let number = line.prefix { $0.isASCII && $0.isNumber }
        guard (1...3).contains(number.count) else { return nil }
        let rest = line.dropFirst(number.count)
        guard rest.hasPrefix(". ") || rest.hasPrefix(") ") else { return nil }
        return ("\(number).", rest.dropFirst(2).trimmingCharacters(in: .whitespaces))
    }

    private static func isRuler(_ line: String) -> Bool {
        let line = line.trimmingCharacters(in: .whitespaces)
        return line.contains("-") && line.contains("|") && line.allSatisfy { "|-: ".contains($0) }
    }

    private static func cells(_ line: String) -> [String] {
        let bar = "\u{1}"
        var line = line.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "\\|", with: bar)
        if line.hasPrefix("|") { line.removeFirst() }
        if line.hasSuffix("|") { line.removeLast() }
        return line.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: bar, with: "|") }
    }
}
