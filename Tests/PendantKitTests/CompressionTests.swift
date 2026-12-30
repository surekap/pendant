import Foundation
import XCTest
@testable import PendantKit

/// Not a check: it writes what whisper hears before and after the change of a file into sound parts, so that a person can
/// compare the texts. `CHINWAGGLE_COMPARE` names a folder with the sound files in `in`. The results go to `out`.
final class CompressionTests: XCTestCase {
    func testWriteBothSoundsForAComparison() async throws {
        guard let folder = ProcessInfo.processInfo.environment["CHINWAGGLE_COMPARE"].map({ URL(fileURLWithPath: $0) }) else { throw XCTSkip("only for a comparison by hand") }
        let out = folder.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        for url in try FileManager.default.contentsOfDirectory(at: folder.appendingPathComponent("in"), includingPropertiesForKeys: nil) {
            let name = url.deletingPathExtension().lastPathComponent
            try AudioFiles.convert(url, to: out.appendingPathComponent("\(name).before.wav"))
            let plan = ImportPlan(file: try await SoundFile.look(at: url), start: .now, timeFrom: .person, device: "Imported")
            try SoundPartStore.write(plan.parts(of: url), to: out.appendingPathComponent("\(name).after.wav"))
        }
    }
}
