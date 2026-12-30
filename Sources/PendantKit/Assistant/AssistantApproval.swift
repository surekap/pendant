import Foundation

/// What the person sees before an action: exactly the arguments that go to the server.
public enum AssistantApproval {
    public struct Line: Equatable, Sendable {
        public var name: String, value: String
    }

    /// Each argument, complete. Text that looks like something else than it is, is written as a code.
    public static func lines(_ arguments: JSONValue) -> [Line] {
        guard case .object(let all) = arguments, !all.isEmpty else { return arguments == [:] ? [] : [Line(name: "", value: shown(arguments.text))] }
        return all.sorted { $0.key < $1.key }.map { Line(name: $0.key.isEmpty ? "(no name)" : name($0.key), value: shown(isClear($0.value) ? $0.value.string! : $0.value.text)) }
    }

    /// Text that is not something else too: "5" and 5 are not the same for a server.
    private static func isClear(_ value: JSONValue) -> Bool { value.string.map { !$0.isEmpty && (try? JSONValue(parsing: $0)) == nil } ?? false }

    /// A name of a server, on one line.
    public static func name(_ text: String) -> String { shown(text.split(whereSeparator: \.isNewline).joined(separator: " ")) }

    /// Characters without a picture, those that turn the direction of the text, and spaces that are no spaces can hide words.
    static func shown(_ text: String) -> String {
        let scalars = Array(text.unicodeScalars), foreign = foreignLetters(scalars)
        var all = "", marks = 0
        for (place, scalar) in scalars.enumerated() {
            marks = [.nonspacingMark, .enclosingMark].contains(scalar.properties.generalCategory) ? marks + 1 : 0
            let isHidden = switch scalar.properties.generalCategory {
            case .control: scalar != "\n" && scalar != "\t"
            case .format, .privateUse, .unassigned, .lineSeparator, .paragraphSeparator: true
            case .spaceSeparator: scalar != " "
            // Also signs that are blank, and more marks on one letter than a script needs: they can cover other lines.
            default: scalar.properties.isDefaultIgnorableCodePoint || [0x2800, 0x1D159, 0x13441, 0x13442].contains(scalar.value) || marks > 4 || foreign.contains(place)
            }
            if isHidden, !joins(scalars, at: place) { all += "⟨U+\(String(scalar.value, radix: 16, uppercase: true))⟩" } else { all.unicodeScalars.append(scalar) }
        }
        return all
    }

    /// Letters that look like Latin ones in a word or an address with Latin letters, such as a Cyrillic "а" in an e-mail address.
    private static func foreignLetters(_ all: [Unicode.Scalar]) -> Set<Int> {
        func isForeign(_ one: Unicode.Scalar) -> Bool {
            switch one.value {
            case 0x3A9, 0x394, 0x3BC, 0x3C0: false // signs of units and of mathematics
            case 0x370...0x3FF, 0x1F00...0x1FFF, 0x400...0x52F, 0x1C80...0x1C8F, 0xA640...0xA69F, 0x530...0x58F, 0x13A0...0x13FF, 0xAB70...0xABBF, 0xFF21...0xFF3A, 0xFF41...0xFF5A, 0x1D400...0x1D7FF: one.properties.isAlphabetic
            default: false
            }
        }
        func isLatin(_ one: Unicode.Scalar) -> Bool { one.isASCII ? one.properties.isAlphabetic : (0xC0...0x24F).contains(one.value) && one.properties.isAlphabetic }
        var found: Set<Int> = []
        func look(_ word: Range<Int>) { if word.contains(where: { isLatin(all[$0]) }) { found.formUnion(word.filter { isForeign(all[$0]) }) } }
        var start = 0
        for end in 0...all.count where end == all.count || all[end].properties.isWhitespace {
            let word = start..<end
            start = end + 1
            // An address counts as one word. In other text, "USB-кабель" is normal.
            if word.dropFirst().dropLast().contains(where: { "@./:".unicodeScalars.contains(all[$0]) }) { look(word); continue }
            var piece = word.lowerBound
            for place in word where !all[place].properties.isAlphabetic {
                look(piece..<place)
                piece = place + 1
            }
            look(piece..<word.upperBound)
        }
        return found
    }

    /// Emoji and some scripts need a sign without a picture at certain places. Everywhere else, such signs can carry hidden words.
    private static func joins(_ all: [Unicode.Scalar], at place: Int) -> Bool {
        func isEmoji(_ one: Unicode.Scalar) -> Bool { one.properties.isEmoji && !one.isASCII }
        func isArabic(_ one: Unicode.Scalar) -> Bool { (0x620...0x6D3).contains(one.value) }
        guard place > 0, ["\u{200C}", "\u{200D}", "\u{FE0F}"].contains(all[place]) else { return false }
        let last = all[place - 1], next = place + 1 < all.count ? all[place + 1] : nil
        if all[place] == "\u{FE0F}" { return isEmoji(last) || (last.properties.isEmoji && next == "\u{20E3}") }
        guard let next else { return false }
        if last.properties.canonicalCombiningClass == .virama { return next.properties.isAlphabetic }
        if all[place] == "\u{200C}" { return isArabic(last) && isArabic(next) }
        return isEmoji(next) && (isEmoji(last) || (last == "\u{FE0F}" && place > 1 && isEmoji(all[place - 2])))
    }
}
