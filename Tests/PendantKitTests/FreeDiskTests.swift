import XCTest
@testable import PendantKit

final class FreeDiskTests: XCTestCase {
    /// One `URL` value read twice with a 300 MB file written between the reads. A `URL` caches the values it has
    /// read, so a reader that does not clear them gives the first number again.
    func testAReadAfterWritingAFileSeesTheSmallerFreeSpace() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("freedisk-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let url = folder // the same value for both reads
        let before = try XCTUnwrap(FreeDisk.bytes(at: url))
        let file = folder.appendingPathComponent("filler.bin")
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let handle = try FileHandle(forWritingTo: file)
        let chunk = Data((0..<1_048_576).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
        for _ in 0..<300 { try handle.write(contentsOf: chunk) }
        try handle.synchronize()
        try handle.close()
        let after = try XCTUnwrap(FreeDisk.bytes(at: url))

        XCTAssertLessThan(after, before - 150_000_000, "the second read still shows the first number")
    }
}
