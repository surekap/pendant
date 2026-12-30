import Foundation

/// A diagram as the AI describes it: words and connections, and nothing else. The app draws it. There is no field for an
/// address, a picture, a colour or a script, so a diagram cannot load, run or send anything.
public struct Diagram: Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case mindMap, steps }
    /// Places in `boxes`. The names that the AI gave are not needed any more.
    public struct Line: Equatable, Sendable { public var from: Int, to: Int, text: String? }
    public private(set) var kind: Kind
    public private(set) var title: String
    public private(set) var boxes: [String]
    public private(set) var lines: [Line]
    /// Of the steps: which boxes are next to each other, from the top down.
    public private(set) var layers: [[Int]] = []

    /// One line of the text that says the same as a drawing.
    public struct Item: Equatable, Sendable {
        public var depth = 0
        public var mark = "•"
        public var text: String
        var plain: String { String(repeating: "  ", count: depth) + (mark == "•" ? "-" : mark) + " " + text }
    }

    /// What became of the data.
    public enum Reading: Equatable, Sendable {
        case drawing(Diagram)
        /// It is broken, too large or not known, so its words are a list. It can be empty.
        case list(title: String, [Item])
    }

    static let mostBoxes = 60, mostLines = 120, longest = 80
    /// Side by side.
    static let widest = 6
    /// Of the data. More is not read as a diagram.
    static let mostCharacters = 40_000
    /// Of a list.
    static let mostItems = 200

    // MARK: From the data

    public static func read(_ source: String) -> Reading {
        guard source.utf8.count <= mostCharacters, isFlat(source), let all = try? JSONValue(parsing: source), let object = all.object, let given = object["boxes"]?.array else { return words(of: source) }
        /// Too large, or connected in a wrong way: all words are here. `isKnown` is false when some have no place here.
        var isRight = true, isKnown = Set(object.keys).isSubset(of: ["kind", "title", "boxes", "lines"])
        let title = clean(object["title"]?.string ?? "")
        if title.count > longest { isRight = false }
        if object["title"] != nil, object["title"]?.string == nil { isKnown = false }

        var boxes: [String] = [], places: [String: Int] = [:], twice: Set<String> = []
        for one in given {
            guard let box = one.object, let raw = box["text"]?.string else { isKnown = false; continue }
            let text = clean(raw)
            guard !text.isEmpty else { isKnown = false; continue }
            if !Set(box.keys).isSubset(of: ["id", "text"]) { isKnown = false }
            if text.count > longest { isRight = false }
            if let id = name(box["id"]) { if places.updateValue(boxes.count, forKey: id) != nil { twice.insert(id) } } else { isRight = false }
            boxes.append(text)
        }
        // With two boxes of one name, nobody knows where a line goes.
        for id in twice { places[id] = nil }
        if !twice.isEmpty || boxes.isEmpty { isRight = false }

        var lines: [Line] = []
        if let given = object["lines"] {
            if given.array == nil { isKnown = false }
            for one in given.array ?? [] {
                guard let line = one.object, let from = name(line["from"]).flatMap({ places[$0] }), let to = name(line["to"]).flatMap({ places[$0] }) else { isKnown = false; continue }
                let text = line["text"]?.string.map(clean)
                if !Set(line.keys).isSubset(of: ["from", "to", "text"]) || (line["text"] != nil && text == nil) { isKnown = false }
                if (text?.count ?? 0) > longest { isRight = false }
                let new = Line(from: from, to: to, text: text?.isEmpty == false ? text : nil)
                if !lines.contains(new) { lines.append(new) }
                if lines.count > mostLines { isRight = false }
                // Enough for a list, and `contains` stays quick.
                if lines.count > mostItems { break }
            }
        }
        let kind: Kind? = switch object["kind"]?.string?.lowercased().filter(\.isLetter) {
        case "mindmap": .mindMap
        case "steps", "flowchart": .steps
        default: nil
        }
        guard isRight, isKnown, let kind, boxes.count <= mostBoxes, let new = Diagram(kind, title, boxes, lines) else {
            let names = boxes.count > 1 ? lines.map { "\(boxes[$0.from]) → \(boxes[$0.to])\($0.text.map { " (\($0))" } ?? "")" } : []
            // Then all words come, in the order of the data, so that none is lost.
            guard isKnown else { return words(of: source, and: names) }
            return .list(title: title, shortened(boxes.map { Item(text: $0) } + names.map { Item(text: $0) }))
        }
        return .drawing(new)
    }

    /// Nil when the connections do not fit the kind.
    private init?(_ kind: Kind, _ title: String, _ boxes: [String], _ lines: [Line]) {
        (self.kind, self.title, self.boxes, self.lines) = (kind, title, boxes, lines)
        guard !lines.contains(where: { $0.from == $0.to }), boxes.count == 1 || !lines.isEmpty else { return nil }
        switch kind {
        case .mindMap:
            // One way to each box, from a box at the beginning. So there is no loop. Several beginnings are possible.
            guard Set(lines.map(\.to)).count == lines.count, outline().count == boxes.count else { return nil }
        case .steps:
            layers = Self.layers(boxes.count, lines)
            guard layers.allSatisfy({ $0.count <= Self.widest }) else { return nil }
        }
    }

    private static func name(_ value: JSONValue?) -> String? { value?.string ?? value?.int.map(String.init) }

    /// One line of plain words: no address, no marks of Markdown, and no signs that turn the direction of the text around it.
    static func clean(_ text: String) -> String {
        let hidden = Set<Unicode.Scalar>("\u{202A}\u{202B}\u{202C}\u{202D}\u{202E}\u{2066}\u{2067}\u{2068}\u{2069}\u{200B}\u{FEFF}".unicodeScalars)
        // A letter can have hundreds of marks on it.
        let scalars = text.unicodeScalars.filter { !hidden.contains($0) }.map { CharacterSet.controlCharacters.contains($0) && !"\u{200C}\u{200D}".unicodeScalars.contains($0) ? " " : $0 }
        var one = String(String.UnicodeScalarView(scalars.prefix(2_000)))
        one = one.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "")
        if one.contains("://") { one = AnswerLinks(one).text }
        return one.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// The reader of JSON goes into each level, and hostile data can have thousands. A diagram has three.
    private static func isFlat(_ source: String) -> Bool {
        var depth = 0
        for byte in source.utf8 {
            if byte == UInt8(ascii: "{") || byte == UInt8(ascii: "[") { depth += 1 } else if byte == UInt8(ascii: "}") || byte == UInt8(ascii: "]") { depth = max(0, depth - 1) }
            // Brackets in the words count too, so some more.
            if depth > 40 { return false }
        }
        return true
    }

    /// The words of data that cannot be read, such as an answer that stopped in the middle. One pass over it, because a search
    /// that begins again at each sign takes minutes with bad data.
    private static func words(of source: String, and names: [String] = []) -> Reading {
        let source = Array(source.prefix(mostCharacters)), notWords: Set<String> = ["id", "from", "to", "kind"]
        var title = "", found: [String] = [], place = 0, before = "", last = "", field = ""
        while place < source.count {
            guard source[place] == "\"" else { before.append(source[place]); place += 1; continue }
            var end = place + 1
            while end < source.count, source[end] != "\"" { end += source[end] == "\\" ? 2 : 1 }
            let text = String(source[(place + 1)..<min(end, source.count)]), isValue = before.trimmingCharacters(in: .whitespacesAndNewlines) == ":"
            // In a list of texts, the name of the field is before the list.
            if isValue || before.contains("[") { field = last } else if notWords.contains(field) { field = "" }
            let isName = source.dropFirst(end + 1).first { !$0.isWhitespace } == ":"
            if !isName, !notWords.contains(field), !(field.isEmpty && last.isEmpty) {
                let plain = clean((try? JSONValue(parsing: "[\"\(text)\"]"))?.array?.first?.string ?? text.replacingOccurrences(of: "\\", with: ""))
                if field == "title", title.isEmpty { title = plain } else if plain.contains(where: { $0.isLetter || $0.isNumber }) { found.append(plain) }
            }
            (last, before, place) = (text, "", end + 1)
        }
        return .list(title: String(title.prefix(300)), shortened((found + names).map { Item(text: $0) }))
    }

    private static func shortened(_ all: [Item]) -> [Item] {
        let short = all.map { one in one.text.count > 300 ? Item(depth: one.depth, mark: one.mark, text: one.text.prefix(300) + "…") : one }
        return short.count <= mostItems ? short : Array(short.prefix(mostItems)) + [Item(text: "… (\(short.count - mostItems) more)")]
    }

    // MARK: The connections

    public func children(of box: Int) -> [Line] { lines.filter { $0.from == box } }
    /// The boxes to which no line goes.
    public var beginnings: [Int] { let to = Set(lines.map(\.to)); return boxes.indices.filter { !to.contains($0) } }

    /// The steps from the top down. A line that goes back does not count, so a loop has an end.
    private static func layers(_ count: Int, _ lines: [Line]) -> [[Int]] {
        var next = [[Int]](repeating: [], count: count), hasParent = [Bool](repeating: false, count: count)
        for line in lines { next[line.from].append(line.to); hasParent[line.to] = true }
        var state = [Int](repeating: 0, count: count), order: [Int] = [], kept = [[Int]](repeating: [], count: count)
        for start in (0..<count).filter({ !hasParent[$0] }) + (0..<count).filter({ hasParent[$0] }) where state[start] == 0 {
            var way = [(start, 0)]
            state[start] = 1
            while let (box, place) = way.last {
                guard place < next[box].count else { state[box] = 2; order.append(box); way.removeLast(); continue }
                way[way.count - 1].1 += 1
                let to = next[box][place]
                if state[to] == 1 { continue } // back to a box of this way
                kept[box].append(to)
                if state[to] == 0 { state[to] = 1; way.append((to, 0)) }
            }
        }
        var layer = [Int](repeating: 0, count: count)
        for box in order.reversed() { for to in kept[box] { layer[to] = max(layer[to], layer[box] + 1) } }
        var all = [[Int]](repeating: [], count: (layer.max() ?? -1) + 1)
        for box in 0..<count { all[layer[box]].append(box) }
        // Below its own way in, so that fewer lines cross.
        for row in all.indices.dropFirst() {
            let above = Dictionary(uniqueKeysWithValues: all[row - 1].enumerated().map { ($1, Double($0) - Double(all[row - 1].count - 1) / 2) })
            func middle(_ box: Int) -> Double {
                let from = lines.filter { $0.to == box }.compactMap { above[$0.from] }
                return from.isEmpty ? 0 : from.reduce(0, +) / Double(from.count)
            }
            all[row] = all[row].map { ($0, middle($0)) }.enumerated().sorted { ($0.element.1, $0.offset) < ($1.element.1, $1.offset) }.map(\.element.0)
        }
        return all
    }

    // MARK: The same as text

    /// All facts of the drawing.
    public func outline() -> [Item] {
        switch kind {
        case .mindMap:
            var all: [Item] = [], seen: Set<Int> = [], left = beginnings.reversed().map { ($0, 0, String?.none) }
            while let (box, depth, line) = left.popLast() {
                guard seen.insert(box).inserted else { continue }
                all.append(Item(depth: depth, text: boxes[box] + (line.map { " (\($0))" } ?? "")))
                left += children(of: box).reversed().map { ($0.to, depth + 1, $0.text) }
            }
            return all
        case .steps:
            let order = layers.flatMap { $0 }, numbers = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1, $0 + 1) })
            // The number says enough when each step has only the next one.
            let isRow = lines.count == boxes.count - 1 && lines.allSatisfy { $0.text == nil && numbers[$0.to] == numbers[$0.from]! + 1 }
            return order.map { box in
                let to = isRow ? "" : children(of: box).map { "\($0.text.map { $0 + ": " } ?? "")\(numbers[$0.to]!)" }.joined(separator: ", ")
                return Item(mark: "\(numbers[box]!).", text: boxes[box] + (to.isEmpty ? "" : " → \(to)"))
            }
        }
    }

    static func text(_ title: String, _ items: [Item]) -> String { ((title.isEmpty ? [] : [title]) + items.map(\.plain)).joined(separator: "\n") }
    public var text: String { Self.text(title, outline()) }

    /// An answer for a place that cannot draw, such as the Mac or the clipboard. Each diagram is its text list.
    public static func asText(_ answer: String) -> String {
        AnswerPiece.all(answer).map { piece in
            guard case .diagram(let source, _, _) = piece else { return piece.raw }
            let text = switch read(source) {
            case .drawing(let one): one.text
            case .list(let title, let items): Self.text(title, items)
            }
            return (text.isEmpty ? "(A diagram that cannot be shown.)" : text) + "\n"
        }.reduce(into: "") { all, piece in all += (all.isEmpty || all.hasSuffix("\n") || piece.hasPrefix("\n") ? "" : "\n") + piece }
    }

    public static func isIn(_ answer: String) -> Bool { AnswerPiece.all(answer).contains { if case .diagram = $0 { true } else { false } } }
}

/// The parts of an answer: text, code, and the data of diagrams. A diagram is found by its data: the AI forgets the marks
/// around it, or writes them in the middle of a line.
enum AnswerPiece: Equatable {
    case text(String)
    case code(String, raw: String)
    /// Not closed: more comes, or the answer stopped in the middle.
    case diagram(String, isClosed: Bool, raw: String)

    var raw: String {
        switch self {
        case .text(let raw), .code(_, let raw), .diagram(_, _, let raw): raw
        }
    }

    /// `isComplete`: false while the answer still comes. Then an end that can become a mark or data is held back.
    static func all(_ text: String, isComplete: Bool = true) -> [AnswerPiece] {
        var reader = Reader(Array(text.replacingOccurrences(of: "\r\n", with: "\n").utf8), isComplete)
        reader.read()
        return reader.pieces
    }

    /// One pass: what was looked at is not looked at again. All cuts are at signs of ASCII, so no letter is cut.
    private struct Reader {
        let all: [UInt8], isComplete: Bool
        var pieces: [AnswerPiece] = [], place = 0, textStart = 0, lineStart = 0
        /// The next marks of code. They stay the same until `place` is there.
        private var next = -1

        init(_ all: [UInt8], _ isComplete: Bool) { (self.all, self.isComplete) = (all, isComplete) }

        private static let mark = UInt8(ascii: "`"), open = UInt8(ascii: "{"), line = UInt8(ascii: "\n"), quote = UInt8(ascii: "\"")
        private static let names: Set<String> = ["diagram", "mindmap", "steps", "flowchart"]
        private static func isSpace(_ byte: UInt8) -> Bool { byte == 32 || (9...13).contains(byte) }

        private func string(_ from: Int, _ to: Int) -> String { String(decoding: all[from..<max(from, to)], as: UTF8.self) }
        private func skip(_ from: Int, _ isIn: (UInt8) -> Bool) -> Int { var at = from; while at < all.count, isIn(all[at]) { at += 1 }; return at }
        private func isFence(_ at: Int) -> Bool { at + 2 < all.count && all[at] == Self.mark && all[at + 1] == Self.mark && all[at + 2] == Self.mark }
        private mutating func nextFence(_ from: Int) -> Int {
            if next < from {
                next = from
                while next < all.count, !isFence(next) { next += 1 }
            }
            return next
        }
        private mutating func flush(_ end: Int) {
            if end > textStart { pieces.append(.text(string(textStart, end))) }
        }
        private mutating func go(_ to: Int) {
            for at in place..<to where all[at] == Self.line { lineStart = at + 1 }
            place = to
        }
        private mutating func add(_ piece: AnswerPiece, _ start: Int, _ end: Int) {
            flush(start)
            pieces.append(piece)
            go(end)
            textStart = end
        }

        mutating func read() {
            while place < all.count {
                switch all[place] {
                case Self.line: go(place + 1)
                case Self.mark: guard fence() else { return }
                case Self.open: guard data(place, place, name: nil) else { return }
                default: place += 1
                }
            }
            flush(all.count)
        }

        /// False: the rest waits for more text.
        private mutating func fence() -> Bool {
            let start = place, begin = skip(start) { $0 == Self.mark }
            if begin == all.count, !isComplete { return hold(start) }
            guard begin - start >= 3 else { place = begin; return true }
            let word = skip(begin) { $0 != Self.line && $0 != Self.open && $0 != Self.mark }
            if word == all.count, !isComplete { return hold(start) }
            let name = string(begin, word).lowercased().split(whereSeparator: \.isWhitespace).first.map(String.init) ?? "", first = skip(word, Self.isSpace)
            let isNamed = Self.names.contains(name)
            if isNamed || name.isEmpty || name == "json" {
                if first == all.count, !isComplete {
                    guard isNamed else { return hold(start) }
                    add(.diagram("", isClosed: false, raw: string(start, first)), start, first)
                    return true
                }
                if first < all.count, all[first] == Self.open {
                    let count = pieces.count, line = lineStart
                    guard data(first, start, name: name) else { return false }
                    if pieces.count > count { return true }
                    (place, lineStart) = (start, line)
                }
            }
            // Other code. Its marks are on lines of their own.
            let isAlone = all[lineStart..<start].allSatisfy { Self.isSpace($0) || (48...57).contains($0) || "-*+.)".utf8.contains($0) }
            guard isAlone || isNamed, word == all.count || all[word] == Self.line || name.isEmpty == false && all[word] == Self.open else { place = begin; return true }
            let isOnLine = word < all.count && all[word] == Self.open, body = isOnLine ? word : min(all.count, skip(word) { $0 != Self.line } + 1)
            var at = body, close: Int?
            if isOnLine, case let mark = nextFence(word), mark < all.count { close = mark }
            while !isOnLine, at < all.count, close == nil {
                let sign = skip(at) { Self.isSpace($0) && $0 != Self.line }
                if isFence(sign) { close = at } else { at = min(all.count, skip(sign) { $0 != Self.line } + 1) }
            }
            var end = close.map { mark in skip(skip(mark) { Self.isSpace($0) }) { $0 == Self.mark } } ?? all.count
            // Words after the marks are not code.
            if case let space = skip(end, { $0 == 32 || $0 == 9 }), space == all.count || all[space] == Self.line { end = min(all.count, space + 1) }
            var code = string(body, close ?? all.count)
            if close != nil, code.hasSuffix("\n") { code.removeLast() }
            add(.code(code, raw: string(start, end)), start, end)
            return true
        }

        private mutating func hold(_ from: Int) -> Bool {
            flush(from)
            return false
        }

        /// Is a diagram at `begin`? Then it is a piece, with its marks from `start` on. `name`: of the marks, nil without marks.
        private mutating func data(_ begin: Int, _ start: Int, name: String?) -> Bool {
            let isNamed = name.map(Self.names.contains) ?? false, first = skip(begin + 1, Self.isSpace)
            guard isNamed || first == all.count || all[first] == Self.quote else { place = begin + 1; return true }
            if !isNamed, first < all.count {
                // After the first name comes a colon. `{"title"` in a sentence is no data.
                let quote = skip(first + 1) { $0 != Self.quote && $0 != Self.line }, colon = skip(min(all.count, quote + 1), Self.isSpace)
                guard colon == all.count || all[colon] == UInt8(ascii: ":") else { place = begin + 1; return true }
            }
            // The marks of the end are the last place where it can end.
            let limit = nextFence(begin)
            var end = Self.end(all, begin, limit)
            let body = string(begin, end ?? limit), hasBoxes = body.range(of: #""boxes"\s*:\s*\["#, options: .regularExpression) != nil
            if end == nil, limit == all.count, !isComplete {
                // A name of a field that can be the first one of a diagram.
                let field = string(first, all.count).dropFirst().prefix { $0 != "\"" }, canBe = ["kind", "title", "boxes", "lines"].contains { $0.hasPrefix(field) }
                if hasBoxes || isNamed || canBe { add(.diagram(body, isClosed: false, raw: string(start, limit)), start, limit); return true }
                // With marks it is other code. Without them, nobody knows yet.
                return name == nil ? hold(start) : true
            }
            guard isNamed || hasBoxes && (end == nil || body.contains("\"text\"") && (body.contains("\"kind\"") || body.contains("\"lines\""))) else {
                go(end ?? limit)
                return true
            }
            if end == nil, limit == all.count {
                // It stopped in the middle, or a sign is missing. Other words can follow on a new line.
                var at = begin
                while at < limit, end == nil {
                    let after = skip(at, Self.isSpace)
                    if after > at, after < limit, all[at..<after].contains(Self.line), !"{}[]\",:".utf8.contains(all[after]) { end = at }
                    at = max(after, at + 1)
                }
            }
            var after = end ?? limit
            // Signs that are too many.
            let stray = skip(after) { Self.isSpace($0) || "]},;".utf8.contains($0) }
            if stray > after, all[after..<stray].contains(where: { !Self.isSpace($0) }) || stray < all.count && all[stray] == Self.mark { after = stray }
            // Without marks at the beginning, only marks alone on the next line belong to it.
            let marks = skip(after, Self.isSpace), rest = isFence(marks) ? skip(marks) { $0 == Self.mark } : marks
            let isAlone = all[(end ?? limit)..<marks].count(where: { $0 == Self.line }) == 1 && (rest == all.count || all[rest] == Self.line)
            if rest > marks, name != nil || isAlone { after = rest }
            let space = skip(after) { $0 == 32 || $0 == 9 }
            if space < all.count, all[space] == Self.line { after = space + 1 }
            add(.diagram(string(begin, end ?? limit), isClosed: true, raw: string(start, after)), start, after)
            return true
        }

        /// The place after the last bracket of the data.
        private static func end(_ all: [UInt8], _ begin: Int, _ limit: Int) -> Int? {
            var depth = 0, isInside = false, isEscaped = false
            for at in begin..<limit {
                let byte = all[at]
                if isEscaped { isEscaped = false } else if isInside {
                    if byte == UInt8(ascii: "\\") { isEscaped = true } else if byte == quote { isInside = false }
                } else if byte == quote { isInside = true } else if byte == open { depth += 1 } else if byte == UInt8(ascii: "}") {
                    depth -= 1
                    if depth == 0 { return at + 1 }
                }
            }
            return nil
        }
    }
}
