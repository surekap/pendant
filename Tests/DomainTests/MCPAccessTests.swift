import Domain
import Foundation
import XCTest

final class MCPAccessTests: XCTestCase {
    func testPermissionIsPerLibraryAndFailsClosed() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertFalse(MCPAccess.load(in: root).enabled)
        var permission = MCPAccess()
        permission.enabled = true
        permission.tag = "Garden"
        try permission.save(in: root)
        XCTAssertEqual(MCPAccess.load(in: root), permission)
        XCTAssertFalse(MCPAccess.load(in: root.appendingPathComponent("Other")).enabled)
        permission.enabled = false
        try permission.save(in: root)
        XCTAssertEqual(MCPAccess.load(in: root), permission)
        let file = root.appendingPathComponent("mcp-access.json")
        try Data(#"{"enabled":true}"#.utf8).write(to: file)
        XCTAssertFalse(MCPAccess.load(in: root).enabled)
    }
}
