import XCTest
@testable import PendantKit

final class AssistantSkillTests: XCTestCase {
    func testASkillOfClaude() throws {
        let skill = try XCTUnwrap(AssistantSkill(markdown: "---\r\nname: tea-notes\r\ndescription: >\r\n  Writes notes\r\n  about tea.\r\nallowed-tools: Read, Bash(ls:*)\r\n---\r\n# Tea\r\nWrite one line.", name: "SKILL"))
        XCTAssertEqual(skill.name, "tea-notes")
        XCTAssertEqual(skill.description, "Writes notes about tea.")
        XCTAssertEqual(skill.text, "# Tea\nWrite one line.")
        XCTAssertTrue(skill.needsProgram)
    }

    func testAPlainText() throws {
        let skill = try XCTUnwrap(AssistantSkill(markdown: "# How I write mail\nShort.", name: "mail"))
        XCTAssertEqual(skill.name, "mail")
        XCTAssertEqual(skill.description, "How I write mail")
        XCTAssertFalse(skill.needsProgram)
        XCTAssertNil(AssistantSkill(markdown: "---\nname: a\n---\n \n", name: "a"))
        XCTAssertNil(AssistantSkill(markdown: String(repeating: "x", count: AssistantSkill.longest + 1), name: "a"))
    }

    func testALongSkillComesInParts() async throws {
        let text = (0..<3_000).map { "Line \($0)" }.joined(separator: "\n"), skill = try XCTUnwrap(AssistantSkill(markdown: text, name: "long")), tool = try XCTUnwrap(AssistantSkill.tool(for: [skill]))
        var all = ""
        for part in 1...(text.count / AssistantSkill.part + 1) {
            let one = try await tool.run(["name": "long", "part": .int(part)])
            XCTAssertLessThanOrEqual(one.count, AssistantLimits().result)
            all += one.split(separator: "\n", maxSplits: 1)[1]
        }
        XCTAssertEqual(all, text)
        let none = try await tool.run(["name": "long", "part": 99])
        XCTAssertTrue(none.contains("parts"))
        XCTAssertNil(AssistantSkill.tool(for: []))
    }

    func testAnApprovalShowsAllAndHidesNothing() {
        XCTAssertEqual(AssistantApproval.lines(["to": "a@example.com", "body": "Hi\nyou", "count": 2]).map { "\($0.name)=\($0.value)" }, ["body=Hi\nyou", "count=2", "to=a@example.com"])
        XCTAssertEqual(AssistantApproval.lines(["to": "a\u{202E}moc.live\u{200B}"]).first?.value, "a⟨U+202E⟩moc.live⟨U+200B⟩")
        XCTAssertEqual(AssistantApproval.lines(["name": "आशा 👩‍🍳"]).first?.value, "आशा 👩‍🍳")
        let long = String(repeating: "x", count: 20_000)
        XCTAssertEqual(AssistantApproval.lines(["text": .string(long)]).first?.value, long)
        XCTAssertEqual(AssistantApproval.lines([:]), [])
    }
}
