import Foundation

public struct LiveLine: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let start: Date
    public let end: Date
    public let text: String
    /// Only when a recognizer of one language wrote it. The shared Indian model does not say what it heard.
    public let language: String?
    /// Audio is missing here, and there is no text.
    public let isGap: Bool

    public init(id: UUID = UUID(), start: Date, end: Date, text: String, language: String? = nil, isGap: Bool = false) {
        (self.id, self.start, self.end, self.text, self.language, self.isGap) = (id, start, end, text, language, isGap)
    }
}

/// Finds pauses by their loudness, because Apple counts a pause as a part of the next word.
public struct PauseFinder {
    private static let frame = 320
    private static let shortest: TimeInterval = 0.5
    private static let quietest: Float = 0.003
    private var rest: [Float] = []
    private var levels: [Float] = []
    private var quietSince: TimeInterval?
    private var isTold = true // no pause before the first sound

    public init() {}

    /// Each pause is told one time, when it is half a second long.
    public mutating func take(_ samples: [Float], at start: TimeInterval) -> [Range<TimeInterval>] {
        var time = start - Double(rest.count) / 16_000
        let sound = rest + samples
        let new = stride(from: 0, to: sound.count - Self.frame + 1, by: Self.frame).map { place in
            (sound[place..<place + Self.frame].reduce(0) { $0 + $1 * $1 } / Float(Self.frame)).squareRoot()
        }
        rest = Array(sound[(new.count * Self.frame)...])
        levels = Array((levels + new).suffix(30 * 50)) // the last 30 seconds
        let floor = levels.isEmpty ? 0 : levels.sorted()[levels.count / 10]
        var found: [Range<TimeInterval>] = []
        for level in new {
            if level < max(Self.quietest, floor * 2), level < Self.loud(levels) {
                let since = quietSince ?? time
                quietSince = since
                if !isTold, time + 0.02 - since >= Self.shortest - 0.001 {
                    found.append(since..<since + Self.shortest)
                    isTold = true
                }
            } else {
                (quietSince, isTold) = (nil, false)
            }
            time += 0.02
        }
        return found
    }

    /// Sound that is as loud as nearly everything before it is no pause.
    private static func loud(_ levels: [Float]) -> Float { max(quietest, (levels.max() ?? 0) / 2) }
}

/// Makes lines from what the recognizers say. A line ends at a pause, at the end of a final text, or after 30
/// seconds. With several recognizers, the most confident one writes the line.
public struct LiveLines {
    private struct Heard { var final: [LiveWord] = [], changing: [LiveWord] = [], through: TimeInterval = 0 }
    private struct Cut {
        let time: TimeInterval
        var pause: Range<TimeInterval>?
        var gap: Range<TimeInterval>?

        /// Apple gives a pause to the word after it, or to the last word of a text. The side with more sound decides.
        func isAfter(_ word: LiveWord) -> Bool {
            guard word.end > time else { return true }
            guard let pause, word.start < pause.lowerBound else { return false }
            return pause.lowerBound - word.start >= word.end - pause.upperBound
        }
    }

    static let margin = 0.1
    private static let longest: TimeInterval = 30
    /// So long, a line waits for a recognizer that says nothing.
    private static let patience: TimeInterval = 10
    /// A final text can end a little before the pause.
    private static let slack: TimeInterval = 0.75

    public private(set) var finished: [LiveLine] = []
    public private(set) var changing: [LiveLine] = []
    /// A hint for a time of the session: the languages of the person who speaks. It decides only a small difference.
    /// Nothing gives it yet.
    public var likelyLanguages: ((ClosedRange<TimeInterval>) -> [String])?

    private let origin: Date
    private let recognizers: [LiveRecognizer]
    private var heard: [Heard]
    private var cuts: [Cut] = []
    /// The time of the last finished cut.
    private var done: TimeInterval = 0
    private var last: Int?
    /// The names of the lines after `done`, so that a line keeps its name while it changes.
    private var names: [UUID] = []

    public init(origin: Date, recognizers: [LiveRecognizer]) {
        (self.origin, self.recognizers) = (origin, recognizers)
        heard = Array(repeating: Heard(), count: recognizers.count)
    }

    public mutating func take(_ piece: LivePiece) {
        guard let index = recognizers.firstIndex(of: piece.recognizer) else { return }
        if piece.isFinal {
            heard[index].final += piece.words
            heard[index].changing = []
            heard[index].through = max(heard[index].through, piece.end)
            // The first recognizer sets the ends. Another one does so only where the first one has no words.
            let isAlone = index == 0 || !(heard[0].final + heard[0].changing).contains { $0.start < piece.end }
            if isAlone, !piece.words.isEmpty { cut(Cut(time: piece.end + 0.01)) }
        } else {
            heard[index].changing = piece.words
        }
        update()
    }

    public mutating func pause(_ range: Range<TimeInterval>) {
        cut(Cut(time: (range.lowerBound + range.upperBound) / 2, pause: range))
        update()
    }

    public mutating func gap(_ range: Range<TimeInterval>) {
        cut(Cut(time: (range.lowerBound + range.upperBound) / 2, gap: range))
        update()
    }

    /// The session ended: nothing changes any more.
    public mutating func finish() {
        for index in heard.indices {
            heard[index].final += heard[index].changing
            heard[index].changing = []
            heard[index].through = .infinity
        }
        cut(Cut(time: .greatestFiniteMagnitude))
        update()
    }

    private mutating func cut(_ new: Cut) {
        guard new.time > done || new.gap != nil else { return }
        cuts.insert(new, at: cuts.firstIndex { $0.time > new.time } ?? cuts.count)
    }

    private func isReady(_ cut: Cut) -> Bool {
        let furthest = heard.map(\.through).max() ?? 0
        return heard.allSatisfy { one in
            !one.changing.contains(where: cut.isAfter) && (one.through >= cut.time - Self.slack || furthest >= cut.time + Self.patience)
        }
    }

    private mutating func update() {
        while let cut = cuts.first, isReady(cut) {
            cuts.removeFirst()
            let (lines, writer) = lines(from: done, to: cut, in: &heard, last: last, names: names)
            finished += lines
            names = Array(names.dropFirst(lines.count))
            last = writer
            done = max(done, cut.time)
        }
        changing = []
        var from = done, writer = last, rest = heard
        for cut in cuts + [Cut(time: .infinity)] {
            let (lines, next) = lines(from: from, to: cut, in: &rest, last: writer, names: Array(names.dropFirst(changing.count)))
            changing += lines
            (from, writer) = (cut.time, next)
        }
        names = changing.map(\.id)
    }

    /// Takes the words before the cut out of `heard`. Words that came after their cut was finished go into the next line.
    private func lines(from: TimeInterval, to cut: Cut, in heard: inout [Heard], last: Int?, names: [UUID]) -> ([LiveLine], Int?) {
        var names = names[...]
        func line(_ start: TimeInterval, _ end: TimeInterval, _ text: String, _ language: String?, isGap: Bool = false) -> LiveLine {
            LiveLine(id: names.popFirst() ?? UUID(), start: origin.addingTimeInterval(start), end: origin.addingTimeInterval(end), text: text, language: language, isGap: isGap)
        }
        let candidates = heard.map { ($0.final + $0.changing).filter(cut.isAfter) }
        for index in heard.indices {
            heard[index].final.removeAll(where: cut.isAfter)
            heard[index].changing.removeAll(where: cut.isAfter)
        }
        let writer = choose(candidates, last: last)
        var lines: [LiveLine] = [], group: [LiveWord] = []
        func close() {
            guard let first = group.first, let end = group.last?.end else { return }
            let text = group.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
            let own = writer.map { recognizers[$0].languages } ?? []
            let start = min(max(first.start, lines.isEmpty ? from : 0), end)
            if text.contains(where: { $0.isLetter || $0.isNumber }) {
                lines.append(line(start, end, text, recognizers.count > 1 && own.count == 1 ? own[0] : nil))
            }
            group = []
        }
        for word in writer.map({ candidates[$0] }) ?? [] {
            if let first = group.first, word.end - first.start > Self.longest { close() }
            group.append(word)
        }
        close()
        if let gap = cut.gap { lines.append(line(gap.lowerBound, gap.upperBound, "", nil, isGap: true)) }
        return (lines, writer ?? last)
    }

    /// The recognizer that writes these words. Nil when none has any.
    private func choose(_ candidates: [[LiveWord]], last: Int?) -> Int? {
        var scores: [Int: Double] = [:]
        for (index, words) in candidates.enumerated() where words.contains(where: { $0.text.contains(where: \.isLetter) || $0.text.contains(where: \.isNumber) }) {
            let time = words.reduce(0) { $0 + max(0.01, $1.end - $1.start) }
            scores[index] = words.reduce(0) { $0 + $1.confidence * max(0.01, $1.end - $1.start) } / time
        }
        guard let best = scores.max(by: { ($0.value, -$0.key) < ($1.value, -$1.key) }) else { return nil }
        let close = scores.filter { best.value - $0.value < Self.margin - 1e-9 }
        if close.count > 1, let words = candidates[best.key].first.map({ $0.start...max($0.start, candidates[best.key].last!.end) }),
           let likely = likelyLanguages?(words), let hinted = close.filter({ !Set(recognizers[$0.key].languages).isDisjoint(with: likely) }).max(by: { $0.value < $1.value }) {
            return hinted.key
        }
        return last.flatMap { close[$0] == nil ? nil : $0 } ?? best.key
    }
}
