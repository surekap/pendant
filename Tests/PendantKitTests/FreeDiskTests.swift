import XCTest
@testable import PendantKit

final class FreeDiskTests: XCTestCase {
    /// One `URL` value read again after a file was written. A `URL` caches the values it has read, so a reader that does
    /// not clear them gives exactly the first number each time. Other programs and the system also use and free space, so
    /// the new number can be smaller or larger: it only has to be another one. It can be equal by chance, so there are
    /// a few tries.
    func testAReadAfterWritingAFileIsANewReading() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("freedisk-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let url = folder // the same value for all reads
        let first = try XCTUnwrap(FreeDisk.bytes(at: url))
        let chunk = Data((0..<1_048_576).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
        for number in 1...5 {
            let file = folder.appendingPathComponent("filler-\(number).bin")
            FileManager.default.createFile(atPath: file.path, contents: nil)
            let handle = try FileHandle(forWritingTo: file)
            for _ in 0..<60 { try handle.write(contentsOf: chunk) }
            try handle.synchronize()
            try handle.close()
            if try XCTUnwrap(FreeDisk.bytes(at: url)) != first { return }
        }
        XCTFail("each read still shows the first number")
    }
}
