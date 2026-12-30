import XCTest
@testable import PendantKit

final class AssistantAnswerTests: XCTestCase {
    /// The text comes in pieces of any size.
    private func split(_ text: String, by size: Int) -> SpokenPart.Piece {
        var part = SpokenPart(), all = SpokenPart.Piece(), rest = Substring(text)
        func add(_ one: SpokenPart.Piece) { (all.shown, all.spoken) = (all.shown + one.shown, all.spoken + one.spoken) }
        while !rest.isEmpty {
            add(part.take(String(rest.prefix(size))))
            rest = rest.dropFirst(size)
        }
        add(part.finish())
        return all
    }

    func testTheSpokenPartIsFoundInEachCut() {
        for size in 1...40 {
            XCTAssertEqual(split("<spoken>Yes, at nine.</spoken>\n\n# Plan\n1 < 2 and <b>", by: size), .init(shown: "Yes, at nine.\n\n# Plan\n1 < 2 and <b>", spoken: "Yes, at nine."))
            XCTAssertEqual(split("Only text", by: size), .init(shown: "Only text", spoken: ""))
            XCTAssertEqual(split("<spoken>It was cut", by: size), .init(shown: "It was cut", spoken: "It was cut"))
            XCTAssertEqual(split("<spoken>A.</spoken> B <spoken>C.</spoken>", by: size).spoken, "A.")
        }
    }

    func testAfterAToolTheAnswerHasItsOwnSpokenPart() {
        var part = SpokenPart()
        XCTAssertEqual(part.take("<spoken>I look.</spoken>").spoken, "I look.")
        XCTAssertEqual(part.pause(), .init())
        XCTAssertFalse(part.isFound)
        XCTAssertEqual(part.take("<spoken>At nine.</spoken>"), .init(shown: "\n\nAt nine.", spoken: "At nine."))
        XCTAssertTrue(part.isFound)
    }

    func testTheBeginningHasNoTable() {
        XCTAssertEqual(SpokenPart.beginning(of: "| a | b |\n|---|---|\nTea is good for you. It is warm and sweet. Buy some of it. And more."), ["Tea is good for you.", "It is warm and sweet.", "Buy some of it."])
    }

    // MARK: Addresses

    private let tea = "Rooibos has no caffeine. Chamomile is good too. ([twinings.co.uk](https://twinings.co.uk/collections/redbush-rooibos-tea?utm_source=openai))"

    func testASourceOfTheWebIsBelowTheAnswer() {
        let one = AnswerLinks(tea)
        XCTAssertEqual(one.text, "Rooibos has no caffeine. Chamomile is good too.")
        XCTAssertEqual(one.links.map(\.name), ["twinings.co.uk"])
        XCTAssertEqual(one.links.map(\.url.absoluteString), ["https://twinings.co.uk/collections/redbush-rooibos-tea"])
    }

    func testOtherFormsOfAddresses() {
        for (raw, text, urls) in [
            ("A ([a](https://www.a.com/x?b=1&utm_source=openai&c=2), [b](https://b.org)). B", "A. B", ["https://www.a.com/x?b=1&c=2", "https://b.org"]),
            ("See [the page](https://en.wikipedia.org/wiki/Tea_(drink)) now.", "See the page now.", ["https://en.wikipedia.org/wiki/Tea_(drink)"]),
            ("See https://www.a.com/x.", "See a.com.", ["https://www.a.com/x"]),
            ("[a](https://a.com) and [a](https://a.com)", "a and a", ["https://a.com"]),
            ("Say (yes) or [no] or f(x)", "Say (yes) or [no] or f(x)", []),
            ("```\ncurl https://a.com\n```", "```\ncurl https://a.com\n```", []),
            // The name comes from the address.
            ("[bank.com](https://evil.example/?q=secret)", "evil.example", ["https://evil.example/?q=secret"]),
        ] as [(String, String, [String])] {
            XCTAssertEqual(AnswerLinks(raw).text, text, raw)
            XCTAssertEqual(AnswerLinks(raw).links.map(\.url.absoluteString), urls, raw)
        }
    }

    /// While the text comes, no piece of a link may be on the screen, and nothing goes away again.
    func testALinkThatStillComesIsNeverShown() {
        for raw in [tea + " And more (really).", "See [the page](https://a.com/b) now", "At https://a.com/b it is"] {
            var last = ""
            for count in 0...raw.count {
                let text = AnswerLinks(String(raw.prefix(count)), isComplete: false).text
                for bad in ["[", "](", "http", "utm", "://"] { XCTAssertFalse(text.contains(bad), "\(count): \(text)") }
                XCTAssertTrue(text.hasPrefix(last), "\(last) | \(text)")
                last = text
            }
        }
    }

    func testNoAddressIsSpoken() {
        var cutter = SentenceCutter()
        XCTAssertEqual(cutter.take(tea) + cutter.end(), ["Rooibos has no caffeine.", "Chamomile is good too."])
        XCTAssertEqual(SpokenPart.beginning(of: tea), ["Rooibos has no caffeine.", "Chamomile is good too."])
        XCTAssertEqual(SentenceCutter.spoken("Tea is good ([a.com](https://a.com)). See [the page](https://a.com/b) or www.a.com/c (b.org)."), "Tea is good. See the page or.")
    }

    func testBlocks() {
        let text = "## Teas\nGreen\nBlack\n\n- One\n  goes on\n  - Two\n1. First\n> Said\n---\n| A | B \\| C |\n|:--|--:|\n| 1 |\n| 2 | 3 | 4 |\n```swift\n# no heading\n```\n#tag\n| no table"
        XCTAssertEqual(AnswerBlock.blocks(of: text), [
            .heading(2, "Teas"), .paragraph("Green\nBlack"), .item(depth: 0, mark: "•", "One\ngoes on"), .item(depth: 1, mark: "•", "Two"), .item(depth: 0, mark: "1.", "First"),
            .quote("Said"), .line, .table(["A", "B | C"], [["1", ""], ["2", "3"]]), .code("# no heading"), .paragraph("#tag\n| no table")])
        XCTAssertEqual(AnswerBlock.blocks(of: "```\nstill comes"), [.code("still comes")])
        XCTAssertEqual(AnswerBlock.blocks(of: "2026. A year"), [.paragraph("2026. A year")])
    }

    /// The AI may name only what the person can find.
    func testTheInstructionsNameOnlyWhatIsOnTheScreen() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("ios/App")
        let code = try FileManager.default.contentsOfDirectory(at: app, includingPropertiesForKeys: nil).filter { $0.pathExtension == "swift" }.map { try String(contentsOf: $0, encoding: .utf8) }.joined()
        for access in [AssistantAccess.nothing, .recordings(.twoDays), .recordings(.everything), .one(UUID())] {
            let names = AssistantInstructions.text(searchesWeb: true, access: access).split(separator: "“").dropFirst().map { String($0.prefix { $0 != "”" }) }
            XCTAssertGreaterThan(names.count, 9)
            for name in names { XCTAssertTrue(code.contains("(\"\(name)\""), name) }
        }
    }

    func testTheInstructionsSayHowFarBack() {
        XCTAssertTrue(AssistantInstructions.text(searchesWeb: true, access: .recordings(.week)).contains("of the last 7 days"))
        let id = UUID(), one = AssistantInstructions.text(searchesWeb: true, access: .one(id))
        XCTAssertTrue(one.contains(id.uuidString) && one.contains("any other recording"))
        XCTAssertFalse(AssistantInstructions.text(searchesWeb: true).contains("read_recording"))
    }

    func testTheReaches() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(AssistantReach.allCases.sorted(), [.twoDays, .week, .month, .everything])
        XCTAssertEqual(AssistantReach.allCases.dropLast().map { now.timeIntervalSince($0.begin(at: now)) / 86_400 }, [2, 7, 30])
    }
}
