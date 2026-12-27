import Foundation

/// Per-library permission shared between the Mac app and each independent stdio helper.
/// A missing or unreadable grant must never expand the scope of a request.
public struct MCPAccess: Codable, Equatable, Sendable {
    public var enabled = false
    /// An empty string explicitly selects all recordings. A missing field fails decoding.
    public var tag = ""

    public init() {}

    private static func file(in root: URL) -> URL {
        root.appendingPathComponent("mcp-access.json")
    }

    public static func load(in root: URL) -> Self {
        let file = file(in: root)
        guard (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
            let data = try? Data(contentsOf: file),
            let access = try? JSONDecoder().decode(Self.self, from: data)
        else { return Self() }
        return access
    }

    public func save(in root: URL) throws {
        try JSONEncoder().encode(self).write(to: Self.file(in: root), options: .atomic)
    }
}
