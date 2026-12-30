import Domain
import Foundation

/// The remote servers and text skills of Claude Code on this Mac, for the assistant on the iPhone. The file with the servers
/// also has headers, keys and commands: only the name and the address of a remote server leave this type.
public struct AssistantOfferSource: Sendable {
    public struct Server: Equatable, Identifiable, Sendable {
        public var name: String, address: String
        public var id: String { "server \(address)" }
    }

    public struct Skill: Equatable, Identifiable, Sendable {
        public var folder: String, skill: AssistantSkill
        public var id: String { "skill \(folder)" }
    }

    public struct Found: Equatable, Sendable {
        public var servers: [Server] = [], skills: [Skill] = []
        /// Servers that stay here, because their address can have a key in it.
        public var left: [String] = []
        public init() {}
    }

    /// Fits into one answer, also through iCloud.
    static let mostBytes = 1_000_000

    private let home: URL
    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser) { self.home = home }

    public func find() -> Found {
        var found = Found()
        if let data = try? Data(contentsOf: home.appendingPathComponent(".claude.json")), let all = try? JSONValue(parsing: data)["mcpServers"]?.object {
            for (name, facts) in all.sorted(by: { $0.key < $1.key }) {
                guard ["http", "sse"].contains(facts["type"]?.string ?? ""), let text = facts["url"]?.string else { continue }
                if let address = Self.address(text) { found.servers.append(Server(name: name, address: address)) } else { found.left.append(name) }
            }
        }
        let folder = home.appendingPathComponent(".claude/skills", isDirectory: true)
        for name in ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() {
            let file = folder.appendingPathComponent(name).appendingPathComponent("SKILL.md")
            guard let text = try? String(contentsOf: file, encoding: .utf8), let skill = AssistantSkill(markdown: text, name: name) else { continue }
            found.skills.append(Skill(folder: name, skill: skill))
        }
        return found
    }

    /// Nil when it is not a plain address with HTTPS. Some services put the key into the path.
    static func address(_ text: String) -> String? {
        guard let parts = URLComponents(string: text), parts.scheme?.lowercased() == "https", let host = parts.host, !host.isEmpty,
              parts.query == nil, parts.fragment == nil, parts.user == nil, parts.password == nil else { return nil }
        // The last two parts of the host are the name of the service. In the rest, a long piece, or one with letters and digits or large and small letters mixed, looks like a key.
        func isPlain(_ piece: Substring) -> Bool {
            guard piece.count >= 5 else { return true }
            let hasLetter = piece.contains(where: \.isLetter), hasNumber = piece.contains(where: \.isNumber), isMixed = piece != piece.lowercased() && piece != piece.uppercased()
            return piece.count < 32 && !isMixed && !(hasNumber && (hasLetter || piece.count >= 8))
        }
        return parts.path.split(separator: "/").allSatisfy(isPlain) && host.split(separator: ".").dropLast(2).allSatisfy(isPlain) ? text : nil
    }

    /// What the person ticked. Read again each time, so it is the newest text.
    public func offer(_ chosen: Set<String>) -> AssistantOffer {
        let found = find()
        var offer = AssistantOffer(servers: found.servers.filter { chosen.contains($0.id) }.map { .init(name: $0.name, address: $0.address) }), bytes = 0
        for one in found.skills where chosen.contains(one.id) {
            bytes += one.skill.text.utf8.count + one.skill.description.utf8.count
            guard bytes <= Self.mostBytes else { break }
            offer.skills.append(.init(name: one.skill.name, description: one.skill.description, text: one.skill.text, needsProgram: one.skill.needsProgram))
        }
        return offer
    }
}
