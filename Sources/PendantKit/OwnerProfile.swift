import Foundation

/// Which person in the library is the user. It is kept in `owner.json`, next to `library.json`, so that the app and
/// the command-line tool read the same mark. A later export writes the owner's lines as "You", so one wrong mark
/// puts someone else's words in the user's mouth: only one name can be marked.
public struct OwnerProfile: Codable, Equatable, Sendable {
    public static let fileName = "owner.json"

    /// The marked person's name, trimmed. Nil when nobody is marked. Never an empty string.
    public private(set) var name: String?

    public init(name: String? = nil) { self.name = Self.normalized(name) }

    private enum CodingKeys: String, CodingKey { case name }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = Self.normalized(try container.decodeIfPresent(String.self, forKey: .name))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(name, forKey: .name)
    }

    /// A missing file, an unreadable file and invalid JSON all give no mark. Saving over a bad file is allowed,
    /// because the mark is easy to set again. Needs no app, so the command-line tool can call it.
    public static func load(root: URL) -> OwnerProfile {
        guard let data = try? Data(contentsOf: root.appendingPathComponent(fileName)),
              let profile = try? JSONDecoder().decode(OwnerProfile.self, from: data) else { return OwnerProfile() }
        return profile
    }

    /// Writes the whole file in one step, so a crash cannot leave half a file.
    public func save(root: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: root.appendingPathComponent(Self.fileName), options: .atomic)
    }

    /// True when `person` is the marked name, without regard to case or the spaces at either end. The comparison
    /// does not depend on the language of the Mac.
    public func isOwner(_ person: String) -> Bool {
        guard let name, let other = Self.normalized(person) else { return false }
        return Self.key(name) == Self.key(other)
    }

    /// Marks `person`. Another mark is replaced. An empty name clears the mark.
    public mutating func mark(_ person: String) { name = Self.normalized(person) }

    public mutating func clear() { name = nil }

    /// Follows a rename in the library. The owner's rename, also of case only, moves the mark. A rename to an empty
    /// name (the app then removes the name) clears it. Renaming someone else, also to the owner's name (the app
    /// then merges the two), leaves the mark where it is.
    public mutating func personRenamed(from old: String, to new: String) {
        guard isOwner(old) else { return }
        name = Self.normalized(new)
    }

    /// The one entry of `names` that shows as the owner. A name that is the same as the mark wins, so two people
    /// who differ only in case are never both "me". Otherwise the first match.
    public func matchingPerson(in names: [String]) -> String? {
        guard let name else { return nil }
        if names.contains(name) { return name }
        return names.first { isOwner($0) }
    }

    private static func normalized(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    /// Case-insensitive and not localized.
    private static func key(_ value: String) -> String { value.folding(options: [.caseInsensitive], locale: nil) }
}
