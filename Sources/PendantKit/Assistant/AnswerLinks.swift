import Foundation

/// Takes the addresses out of an answer. The services put them into the text after a web search, also when they may not. The
/// history keeps the text as it came: this is only for the screen and the voice.
public struct AnswerLinks: Equatable, Sendable {
    public struct Link: Equatable, Hashable, Sendable {
        public var url: URL
        /// The site, from the address and not from the AI: a name can lie.
        public var name: String
    }

    public private(set) var text = ""
    public private(set) var links: [Link] = []

    // One pair of brackets can be in an address: ".../Tea_(drink)".
    private static let address = #"https?://(?:[^()\s<>]|\([^()\s]*\))+"#
    private static let link = #"!?\[[^\]\n]*\]\(\s*<?"# + address + #">?(?:\s+"[^"\n]*")?\s*\)"#
    /// "([a](https://a.example), [b](https://b.example))": only sources, with the space before them.
    private static let group = try! NSRegularExpression(pattern: #"(?:\s+|(?<!\]))[(【]\s*(?:"# + link + #"|"# + address + #")(?:[\s,;]*(?:"# + link + #"|"# + address + #"))*\s*[)】]"#)
    private static let one = try! NSRegularExpression(pattern: #"!?\[([^\]\n]*)\]\(\s*<?("# + address + #")>?(?:\s+"[^"\n]*")?\s*\)|<?("# + address + #"(?<![.,;:!?*_]))>?"#)
    /// What can become a link when more text comes. Spaces wait too, because they go away with the sources.
    private static let open = try! NSRegularExpression(pattern: #"(?:(?:\s+|(?<!\]))[(【]\s*(?:(?:"# + link + #"|"# + address + #")[\s,;]*)*)?(?:!?\[[^\]\n]*(?:\](?:\((?:[^()\s]|\([^()\s]*\)?)*(?:\s+"[^"\n]*"?)?\s*)?)?|(?<!\]\()\b(?:h|ht|htt|https?:?/?/?(?:[^()\s]|\([^()\s]*\)?)*)|!)?\s*$"#)
    private static let site = try! NSRegularExpression(pattern: #"^(?:https?://)?(?:[\w-]+\.)+[A-Za-z]{2,}(?:/\S*)?$"#)

    /// `isComplete`: false while the text still comes. Then a link that is not complete is not in `text` yet.
    /// `isSpoken`: also the names of sites, code and the data of diagrams go away.
    public init(_ raw: String, isComplete: Bool = true, isSpoken: Bool = false) {
        let pieces = AnswerPiece.all(raw, isComplete: isComplete)
        for (place, piece) in pieces.enumerated() {
            switch piece {
            case .text(let words): text += clean(words, isOpen: !isComplete && place == pieces.count - 1, isSpoken)
            // The words before and after it are two sentences. While data still comes, it can become text again.
            case .code, .diagram(_, isClosed: true, _): text += isSpoken ? "\n" : piece.raw
            case .diagram: text += isSpoken ? "" : piece.raw
            }
        }
    }

    private mutating func clean(_ raw: String, isOpen: Bool, _ isSpoken: Bool) -> String {
        var text = raw
        if isOpen, let end = Self.open.firstMatch(in: text, range: Self.all(text)).flatMap({ Range($0.range, in: text) }) { text.removeSubrange(end) }
        for match in Self.one.matches(in: text, range: Self.all(text)) { if let found = Self.found(match, text) { add(found.address) } }
        for group in Self.group.matches(in: text, range: Self.all(text)).reversed() {
            guard let range = Range(group.range, in: text) else { continue }
            text.replaceSubrange(range, with: "")
        }
        for match in Self.one.matches(in: text, range: Self.all(text)).reversed() {
            guard let range = Range(match.range, in: text), let found = Self.found(match, text) else { continue }
            let isSite = found.words.isEmpty || Self.site.firstMatch(in: found.words, range: Self.all(found.words)) != nil
            text.replaceSubrange(range, with: isSite ? (isSpoken ? "" : Self.link(found.address)?.name ?? "") : found.words)
        }
        return text
    }

    private static func all(_ text: String) -> NSRange { NSRange(text.startIndex..., in: text) }

    private static func found(_ match: NSTextCheckingResult, _ text: String) -> (words: String, address: String)? {
        func part(_ number: Int) -> String? { Range(match.range(at: number), in: text).map { String(text[$0]) } }
        if let address = part(2) { return (part(1) ?? "", address) }
        return part(3).map { ("", $0) }
    }

    private mutating func add(_ address: String) {
        guard let new = Self.link(address), !links.contains(new) else { return }
        links.append(new)
    }

    /// Without the marks that tell the site where the person comes from.
    static func link(_ address: String) -> Link? {
        // A point or a comma after an address belongs to the sentence.
        guard var parts = URLComponents(string: address.trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?*_"))), let host = parts.host, !host.isEmpty else { return nil }
        let rest = parts.percentEncodedQueryItems?.filter { !$0.name.lowercased().hasPrefix("utm_") } ?? []
        parts.percentEncodedQueryItems = rest.isEmpty ? nil : rest
        return parts.url.map { Link(url: $0, name: host.lowercased().hasPrefix("www.") ? String(host.dropFirst(4)) : host) }
    }
}
