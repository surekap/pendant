import Foundation
@testable import PendantKit
import XCTest

final class DiagramTests: XCTestCase {
    private func json(_ boxes: [(String, String)], _ lines: [(String, String)], _ more: String = "") -> String { json("mindmap", boxes, lines, more) }
    private func json(_ kind: String, _ boxes: [(String, String)], _ lines: [(String, String)], _ more: String = "") -> String {
        let boxes = boxes.map { #"{"id":"\#($0.0)","text":"\#($0.1)"}"# }.joined(separator: ","), lines = lines.map { #"{"from":"\#($0.0)","to":"\#($0.1)"}"# }.joined(separator: ",")
        return #"{"kind":"\#(kind)","title":"Tea house","boxes":[\#(boxes)],"lines":[\#(lines)]\#(more)}"#
    }
    private let shop = [("a", "Tea house"), ("b", "Shop"), ("c", "Money"), ("d", "Opens in April")], ways = [("a", "b"), ("a", "c"), ("b", "d")]
    private func drawing(_ source: String) -> Diagram? { if case .drawing(let one) = Diagram.read(source) { one } else { nil } }
    private func list(_ source: String) -> [String]? { if case .list(_, let all) = Diagram.read(source) { all.map(\.text) } else { nil } }
    private func answer(_ source: String) -> String { "Here it is.\n\n```diagram\n\(source)\n```\n\nAsk for more." }

    func testAMindMapAndItsText() throws {
        let one = try XCTUnwrap(drawing(json(shop, ways)))
        XCTAssertEqual(one.text, "Tea house\n- Tea house\n  - Shop\n    - Opens in April\n  - Money")
        XCTAssertEqual(one.beginnings, [0])
    }

    func testStepsAndTheirText() throws {
        XCTAssertEqual(drawing(json("steps", [("1", "Boil"), ("2", "Wait")], [("1", "2")]))?.text, "Tea house\n1. Boil\n2. Wait")
        let source = #"{"kind":"steps","boxes":[{"id":1,"text":"Ask"},{"id":2,"text":"Agreed?"},{"id":3,"text":"Open"}],"lines":[{"from":1,"to":2},{"from":2,"to":3,"text":"yes"},{"from":2,"to":1,"text":"no"}]}"#
        XCTAssertEqual(drawing(source)?.text, "1. Ask → 2\n2. Agreed? → yes: 3, no: 1\n3. Open")
        XCTAssertEqual(drawing(source)?.layers, [[0], [1], [2]])
    }

    /// Nothing of this can be drawn, all of it ends, and the words stay.
    func testWrongConnectionsBecomeAList() {
        for (name, source) in [
            ("a loop", json([("a", "One"), ("b", "Two")], [("a", "b"), ("b", "a")])),
            ("a loop beside a tree", json([("a", "One"), ("b", "Two"), ("c", "Three")], [("b", "c"), ("c", "b")])),
            ("a line to itself", json("steps", [("a", "One"), ("b", "Two")], [("a", "a"), ("a", "b")])),
            ("two ways to one box", json([("a", "One"), ("b", "Two"), ("c", "Three")], [("a", "c"), ("b", "c")])),
            ("a line to nothing", json([("a", "One"), ("b", "Two")], [("a", "b"), ("a", "x")])),
            ("two boxes with one name", json([("a", "One"), ("a", "Two")], [("a", "a")])),
            ("two boxes with one name, and a line to only one", json([("a", "One"), ("a", "Two"), ("b", "Three")], [("a", "b")])),
            ("no lines", json("steps", [("a", "One"), ("b", "Two")], [])),
            ("another kind", json("pie", [("a", "One"), ("b", "Two")], [("a", "b")])),
            ("another field", json([("a", "One"), ("b", "Two")], [("a", "b")], #","image":"https://a.example/x.png""#)),
            ("a script", #"{"kind":"mindmap","boxes":[{"id":"a","text":"One"},{"id":"b","text":"Two","onclick":"go()"}],"lines":[{"from":"a","to":"b"}]}"#),
            ("no name", #"{"kind":"mindmap","boxes":[{"text":"One"},{"id":"b","text":"Two"}],"lines":[]}"#),
            ("a wrong type", #"{"kind":"mindmap","title":5,"boxes":[{"id":"a","text":"One"},{"id":"b","text":"Two"},7],"lines":"a"}"#),
            ("cut off", #"{"kind":"mindmap","boxes":[{"id":"a","text":"One"},{"id":"b","text":"Two"},{"id":"c","te"#),
        ] {
            let all = list(source)
            XCTAssertEqual(all.map { Array($0.prefix(2)) }, ["One", "Two"], name)
            XCTAssertFalse(all!.joined().contains("https") || all!.joined().contains("{"), name)
        }
        XCTAssertEqual(list(json([("a", "One"), ("b", "Two")], [("a", "b"), ("b", "a")])), ["One", "Two", "One → Two", "Two → One"])
        for empty in ["", "{", "{}", "null", "[]", #"{"boxes":[]}"#, #"{"boxes":{}}"#] { XCTAssertEqual(list(empty), [], empty) }
    }

    /// Two trees, and two boxes with the same words, are fine.
    func testABoxWithoutAParentAndEqualWords() throws {
        let one = try XCTUnwrap(drawing(json([("a", "One"), ("b", "Tea"), ("c", "Tea"), ("d", "Alone")], [("a", "b"), ("a", "c")])))
        XCTAssertEqual(one.beginnings, [0, 3])
        XCTAssertEqual(one.outline().map(\.text), ["One", "Tea", "Tea", "Alone"])
        check(one)
    }

    func testTooLargeBecomesAList() {
        func row(_ count: Int) -> String { json("steps", (0..<count).map { ("\($0)", "Step \($0)") }, (1..<count).map { ("\($0 - 1)", "\($0)") }) }
        XCTAssertNotNil(drawing(row(60)))
        XCTAssertEqual(list(row(61))?.prefix(61).last, "Step 60")
        XCTAssertNotNil(list(json([("a", String(repeating: "a", count: 81))], [])))
        XCTAssertNotNil(drawing(json([("a", String(repeating: "a", count: 80))], [])))
        XCTAssertNotNil(list(json("steps", [("a", "One")] + (0..<7).map { ("b\($0)", "Side") }, (0..<7).map { ("a", "b\($0)") })))
        let started = Date.now
        XCTAssertEqual(list(row(20_000))?.count, 201) // more says how much is missing
        _ = list(String(repeating: "{", count: 500_000))
        _ = list(#"{"boxes":"# + String(repeating: "[", count: 9_000))
        _ = AnswerBlock.blocks(of: String(repeating: "{\"a\":1} ", count: 40_000))
        _ = AnswerBlock.blocks(of: "{\"boxes\":[" + String(repeating: "\n", count: 300_000))
        _ = AnswerBlock.blocks(of: String(repeating: "{\"title\": ", count: 40_000))
        _ = AnswerBlock.blocks(of: String(repeating: "{\"title\" ", count: 40_000))
        _ = AnswerBlock.blocks(of: String(repeating: "`` {\"title\" }{\"", count: 40_000), isComplete: false)
        _ = list(#"{"boxes":["# + String(repeating: #"{"text":"\"#, count: 5_000))
        XCTAssertLessThan(Date.now.timeIntervalSince(started), 5)
    }

    func testWordsAreOnlyWords() {
        XCTAssertEqual(Diagram.clean("**Tea**\n`x` https:`//b.example  \u{202E}house [shop](https://a.example/?q=1) \u{0007}"), "Tea x b.example house shop")
        XCTAssertEqual(Diagram.clean("क्षत्रिय చాయ్ क्‍ष"), "क्षत्रिय చాయ్ क्‍ष") // the joiner is a part of the word
    }

    // MARK: In an answer

    func testTheDataIsNeverShownWhileItComes() {
        for source in [json(shop, ways), "{\n  \"kind\": \"steps\",\n\n  \"boxes\": [\n{\"id\":\"a\",\"text\":\"Tea\"}]}"] {
            for all in [answer(source), "Here it is.\n\(source)\nAsk for more.", "Here it is.\n```json\n\(source)\n```\n", "```\n\(source)\n```"] {
                for count in 0...all.count {
                    let links = AnswerLinks(String(all.prefix(count)), isComplete: false)
                    for block in AnswerBlock.blocks(of: links.text, isComplete: false) {
                        switch block {
                        case .diagram, .list, .drawing: break
                        case .paragraph(let text): XCTAssertFalse(text.contains("{") || text.contains("`") || text.contains("\""), "\(count): \(text)")
                        default: XCTFail("\(count): \(block)")
                        }
                    }
                }
            }
        }
    }

    func testAnAnswerWithADiagram() {
        let blocks = AnswerBlock.blocks(of: answer(json(shop, ways)))
        XCTAssertEqual(blocks.count, 3)
        XCTAssertEqual(blocks.first, .paragraph("Here it is."))
        guard case .diagram? = blocks.dropFirst().first else { return XCTFail() }
        // The answer stopped in the middle.
        let half = AnswerBlock.blocks(of: "Here.\n```diagram\n" + json(shop, ways).prefix(110))
        guard case .list("Tea house", let items)? = half.last else { return XCTFail("\(half)") }
        XCTAssertEqual(items.first?.text, "Tea house")
        // Other code and other brackets stay.
        XCTAssertEqual(AnswerBlock.blocks(of: "```json\n{\"a\": 1}\n```"), [.code("{\"a\": 1}")])
        XCTAssertEqual(AnswerBlock.blocks(of: "```json\n{\"boxes\": 3, \"size\": \"L\"}\n```"), [.code("{\"boxes\": 3, \"size\": \"L\"}")])
        XCTAssertEqual(AnswerBlock.blocks(of: "```json\n{\"boxes\":[{\"x\":1,\"text\":\"Hi\"}]}\n```"), [.code("{\"boxes\":[{\"x\":1,\"text\":\"Hi\"}]}")])
        XCTAssertEqual(AnswerBlock.blocks(of: "```json {\"a\": 1}```\nMore.\nEnd."), [.code("{\"a\": 1}"), .paragraph("More.\nEnd.")])
        XCTAssertEqual(AnswerBlock.blocks(of: "```\ncode\n``` Ask for more."), [.code("code"), .paragraph("Ask for more.")])
        XCTAssertEqual(AnswerBlock.blocks(of: "It begins with `{\"title\"`.\n\n```swift\nlet a = 1\n```\nMore."), [.paragraph("It begins with `{\"title\"`."), .code("let a = 1"), .paragraph("More.")])
        XCTAssertEqual(AnswerBlock.blocks(of: "Say `{\"title\"` first. Then", isComplete: false), [.paragraph("Say `{\"title\"` first. Then")])
        XCTAssertEqual(AnswerBlock.blocks(of: "```mermaid\nA->>B: Hello\n```\nMore."), [.code("A->>B: Hello"), .paragraph("More.")])
        XCTAssertEqual(AnswerBlock.blocks(of: "```steps\n1. Boil\n2. Wait\n```"), [.code("1. Boil\n2. Wait")])
        XCTAssertEqual(AnswerBlock.blocks(of: "```swift\nlet a = 1\n```\nUse `a`."), [.code("let a = 1"), .paragraph("Use `a`.")])
        XCTAssertEqual(AnswerBlock.blocks(of: "{ a set }\n{\"a\": 1}"), [.paragraph("{ a set }\n{\"a\": 1}")])
    }

    /// The AI forgets marks, or puts them in a wrong place. No word is lost, and no data is shown or spoken.
    func testMarksInAWrongPlace() {
        let data = json(shop, ways), lines = data.replacingOccurrences(of: ",{", with: ",\n\n{")
        for (all, isDrawn) in [("Here it is.\n```diagram\n\(data)```\nAsk for more.", true), ("Here it is.\n```diagram\n\(data)\nAsk for more.", true), ("Here it is.\n```diagram\n\(data)\n``` Ask for more.", true),
                               ("Here it is.\n\(data) Ask for more.", true), ("Here it is.\n```diagram \(data)```\nAsk for more.", true), ("Here it is. \(data)\nAsk for more.", true),
                               ("Here it is.\n- \(data)\nAsk for more.", true), ("Here it is.\n> ```diagram\n\(data)\n```\nAsk for more.", true), ("Here it is. ```diagram\n\(data)\n```\nAsk for more.", true),
                               ("Here it is.\n\(lines)\n\nAsk for more.", true), ("Here it is.\n```diagram\n\(data)]}\n```\nAsk for more.", true),
                               ("Here it is.\n\(data)\n```\nAsk for more.", true), ("Here it is.\n\(data.dropLast(2))\nAsk for more.", false),
                               ("Here it is.\n```diagram\n\(data.dropLast(2))\n```\nAsk for more.", false), ("Here it is.\n\(lines.dropLast(2))\n\nAsk for more.", false)] {
            let blocks = AnswerBlock.blocks(of: all)
            XCTAssertEqual(blocks.count, 3, "\(all): \(blocks)")
            XCTAssertEqual([blocks.first, blocks.last], [.paragraph("Here it is."), .paragraph("Ask for more.")], all)
            switch blocks[1] {
            case .diagram: XCTAssertTrue(isDrawn, all)
            case .list(_, let items): XCTAssertFalse(isDrawn, all); XCTAssertEqual(items.first?.text, "Tea house")
            default: XCTFail(all)
            }
            var ready = "", said: [String] = [], cutter = SentenceCutter()
            for count in 0...all.count {
                let text = AnswerLinks(String(all.prefix(count)), isComplete: count == all.count, isSpoken: true).text
                XCTAssertTrue(text.hasPrefix(ready), "\(count) \(all)")
                said += cutter.take(String(text.dropFirst(ready.count)))
                ready = text
            }
            XCTAssertFalse((said + cutter.end()).joined().contains { "{\"".contains($0) }, "\(said)")
            XCTAssertEqual(SpokenPart.beginning(of: all).first, "Here it is.")
            XCTAssertEqual(SpokenPart.beginning(of: all).last, "Ask for more.", all)
        }
    }

    /// Any order of marks, data and words: nothing crashes or hangs, and the pieces are together exactly the answer.
    func testAnyOrderOfMarksAndData() {
        let parts = ["```", "``", "`", "diagram", "json", "swift", "\n", "\n\n", " ", "{", "}", "]", "\"", ":", "{\"", "{\"kind\": ", "\"boxes\": [", "\"text\": \"चाय\"", "word", "- ", "> ", json(shop, ways), "```diagram\n", "\n```\n"]
        var random = SystemRandomNumberGenerator()
        for _ in 0..<6_000 {
            let all = (0..<Int.random(in: 1...14, using: &random)).map { _ in parts.randomElement(using: &random)! }.joined()
            XCTAssertEqual(AnswerPiece.all(all).map(\.raw).joined(), all)
            XCTAssertTrue(all.hasPrefix(AnswerPiece.all(all, isComplete: false).map(\.raw).joined()), all)
            _ = AnswerBlock.blocks(of: all)
        }
    }

    func testNoWordIsLostInAList() {
        XCTAssertEqual(list(#"{"kind":"steps","boxes":[{"id":"a","text":"One"},{"id":"b","label":"Two"},"Three"],"lines":[{"from":"a","to":"x","text":"only if the bank agrees"}]}"#), ["One", "Two", "Three", "only if the bank agrees"])
    }

    func testTheVoiceNeverReadsTheData() {
        for all in [answer(json(shop, ways)), "Here it is.\n\(json(shop, ways))\nAsk for more."] {
            XCTAssertEqual(SpokenPart.beginning(of: all), ["Here it is.", "Ask for more."])
            // As the answer comes, in pieces of each size.
            var ready = "", said: [String] = [], cutter = SentenceCutter()
            for count in 0...all.count {
                let text = AnswerLinks(String(all.prefix(count)), isComplete: count == all.count, isSpoken: true).text
                XCTAssertTrue(text.hasPrefix(ready), "\(count)")
                said += cutter.take(String(text.dropFirst(ready.count)))
                ready = text
            }
            XCTAssertEqual(said + cutter.end(), ["Here it is.", "Ask for more."])
        }
    }

    func testTheMacGetsTheTextList() throws {
        var turn = AssistantSession.Turn(asked: .now, question: "Map?", start: .typed)
        turn.answer = answer(json(shop, ways))
        let text = try XCTUnwrap(AssistantSession(provider: .claude, model: "one", turns: [turn]).part()?.header.session?.lines.last?.text)
        XCTAssertEqual(text, "Here it is.\n\nTea house\n- Tea house\n  - Shop\n    - Opens in April\n  - Money\n\nAsk for more.")
        XCTAssertEqual(Diagram.asText("No diagram.\n```\ncode\n```"), "No diagram.\n```\ncode\n```")
        XCTAssertEqual(Diagram.asText("```diagram\n{}\n```"), "(A diagram that cannot be shown.)\n")
    }

    /// The example that the AI gets must be right.
    func testTheExampleInTheInstructionsIsDrawn() throws {
        let text = AssistantInstructions.text(searchesWeb: true)
        XCTAssertTrue(Diagram.isIn(text))
        XCTAssertTrue(AnswerBlock.blocks(of: text).contains { if case .diagram(let one) = $0 { one.boxes.count == 3 } else { false } })
    }

    // MARK: The layout

    /// No box is on another one, and all is on the picture. No line of steps crosses a box.
    private func check(_ one: Diagram, file: StaticString = #filePath, line: UInt = #line) {
        let sizes = one.boxes.map { CGSize(width: 40 + CGFloat($0.count * 7 % 130), height: 30 + CGFloat($0.count / 20) * 18) }
        let layout = DiagramLayout(one, boxes: sizes, labels: one.lines.map { $0.text.map { CGSize(width: CGFloat($0.count) * 7, height: 16) } })
        let ground = CGRect(origin: .zero, size: layout.size)
        XCTAssertEqual(layout.boxes.count, one.boxes.count, file: file, line: line)
        for (place, box) in layout.boxes.enumerated() {
            XCTAssertTrue(ground.contains(box), file: file, line: line)
            for other in layout.boxes.dropFirst(place + 1) { XCTAssertFalse(box.insetBy(dx: 1, dy: 1).intersects(other), "\(box) \(other)", file: file, line: line) }
        }
        XCTAssertEqual(layout.ways.count, one.lines.count, file: file, line: line)
        for way in layout.ways where !way.isCurve {
            for (a, b) in zip(way.points, way.points.dropFirst()) {
                let part = CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y)).insetBy(dx: -0.1, dy: -0.1)
                for box in layout.boxes { XCTAssertFalse(box.insetBy(dx: 1, dy: 1).intersects(part), "\(box) \(part)", file: file, line: line) }
            }
        }
        for way in layout.ways { if let label = way.label { XCTAssertTrue(ground.contains(label), file: file, line: line) } }
    }

    /// Any connections: each one is drawn right or becomes a list, and never hangs.
    func testManyDiagrams() {
        var random = SystemRandomNumberGenerator(), drawn = 0
        for round in 0..<600 {
            let count = Int.random(in: 1...(round % 10 == 0 ? 60 : 12), using: &random), isMap = round % 2 == 0
            let boxes = (0..<count).map { ("\($0)", String(repeating: "word ", count: Int.random(in: 1...15, using: &random))) }
            var lines = isMap ? (1..<max(1, count)).map { ("\(Int.random(in: 0..<$0, using: &random))", "\($0)") } : (0..<Int.random(in: 0...count * 2, using: &random)).map { _ in ("\(Int.random(in: 0..<count, using: &random))", "\(Int.random(in: 0..<count, using: &random))") }.filter { $0.0 != $0.1 }
            if isMap, round % 7 == 0, count > 2 { lines.append(("\(count - 1)", "0")) }
            guard let one = drawing(json(isMap ? "mindmap" : "steps", boxes, lines)) else { continue }
            drawn += 1
            XCTAssertEqual(one.outline().count, count)
            check(one)
        }
        XCTAssertGreaterThan(drawn, 250)
    }

    func testLongWaysAndWordsOnLines() throws {
        let source = #"{"kind":"steps","boxes":[{"id":"a","text":"Ask"},{"id":"b","text":"Agreed?"},{"id":"c","text":"Pay"},{"id":"d","text":"Open"}],"lines":[{"from":"a","to":"b"},{"from":"b","to":"c","text":"yes, with a long reason"},{"from":"c","to":"d"},{"from":"b","to":"a","text":"no"},{"from":"a","to":"d","text":"free"},{"from":"d","to":"a"}]}"#
        check(try XCTUnwrap(drawing(source)))
    }
}
