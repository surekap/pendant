import Foundation

/// The answer of `GET /v1/assistant`: what the person ticked on the Mac for the assistant on the iPhone.
/// It never has a header, a key or a token: the person signs in at each server on the iPhone.
public struct AssistantOffer: Codable, Equatable, Sendable {
    public struct Server: Codable, Equatable, Sendable {
        public var name: String
        public var address: String
        public init(name: String, address: String) { (self.name, self.address) = (name, address) }
    }

    public struct Skill: Codable, Equatable, Sendable {
        public var name: String
        public var description: String
        public var text: String
        public var needsProgram: Bool
        public init(name: String, description: String, text: String, needsProgram: Bool) { (self.name, self.description, self.text, self.needsProgram) = (name, description, text, needsProgram) }
    }

    public var servers: [Server]
    public var skills: [Skill]
    public init(servers: [Server] = [], skills: [Skill] = []) { (self.servers, self.skills) = (servers, skills) }
}
