import Foundation

/// A text that says how to do a task, such as a SKILL.md of Claude. It cannot run a program, and it permits nothing.
public struct AssistantSkill: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var description: String
    public var text: String
    public var isOn: Bool
    /// Some of its steps need a program, and an iPhone has none.
    public var needsProgram: Bool

    static let longest = 200_000
    /// Characters in one part of `read_skill`.
    static let part = 11_000

    /// Nil when there is no text. `name`: of the file, when the text does not say one.
    public init?(markdown: String, name: String) {
        let markdown = markdown.replacingOccurrences(of: "\r\n", with: "\n")
        let (facts, body) = Self.split(markdown), text = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= Self.longest else { return nil }
        let title = facts["name"] ?? name, first = text.split(separator: "\n").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "# ")) }.first { !$0.isEmpty } ?? ""
        (id, self.name, self.text, isOn) = (UUID(), String((title.isEmpty ? "Skill" : title).prefix(80)), text, true)
        description = String((facts["description"] ?? first).prefix(600))
        let tools = facts["allowed-tools"] ?? ""
        needsProgram = tools.contains("Bash") || text.contains("scripts/") || text.contains("```bash") || text.contains("```sh")
    }

    /// The lines between the first two "---", as names and values. It knows the simple values, and blocks with ">" or "|".
    static func split(_ markdown: String) -> ([String: String], String) {
        var lines = markdown.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---", let end = lines.dropFirst().firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" }) else { return ([:], markdown) }
        var facts: [String: String] = [:], key: String?
        for line in lines[1..<end] {
            if line.first?.isWhitespace == true || line.isEmpty {
                guard let key else { continue }
                facts[key] = [facts[key] ?? "", line.trimmingCharacters(in: .whitespaces)].filter { !$0.isEmpty }.joined(separator: " ")
            } else if let colon = line.firstIndex(of: ":") {
                let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                var value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                if [">", "|", ">-", "|-", ">+", "|+"].contains(value) { value = "" }
                if value.count > 1, let quote = value.first, quote == value.last, "\"'".contains(quote) { value = String(value.dropFirst().dropLast()) }
                (key, facts[name]) = (name, value)
            }
        }
        lines.removeSubrange(0...end)
        return (facts.filter { !$0.value.isEmpty }, lines.joined(separator: "\n"))
    }

    /// The tool that gives the text of a skill. Nil without skills.
    public static func tool(for skills: [AssistantSkill]) -> AssistantTool? {
        guard !skills.isEmpty else { return nil }
        let names = skills.map { JSONValue.string($0.name) }
        let spec = AssistantToolSpec(name: "read_skill", description: "Gives the text of a skill of the person: how to do a task. Read it before you do such a task.",
            schema: ["type": "object", "additionalProperties": false, "required": ["name"], "properties": ["name": ["type": "string", "enum": .array(names)], "part": ["type": "integer", "description": "1 at first. A long text says how many parts it has."]]])
        return AssistantTool(spec, kind: .looks) { arguments in
            guard let skill = skills.first(where: { $0.name == arguments["name"]?.string }) else { return "There is no such skill." }
            return skill.part(arguments["part"]?.int ?? 1)
        }
    }

    func part(_ number: Int) -> String {
        let count = (text.count + Self.part - 1) / Self.part
        guard (1...count).contains(number) else { return "This skill has \(count) parts." }
        let piece = text.dropFirst((number - 1) * Self.part).prefix(Self.part)
        return (count == 1 ? "" : "[Part \(number) of \(count)]\n") + piece
    }
}
