import Foundation
import XCTest
@testable import PendantKit

final class LiveOpusStreamTests: XCTestCase {
    func testPiecesSoundLikeOneDecode() throws {
        let packets = try PageFixtures.encodedPackets(frameSizes: Array(repeating: 320, count: 30))
        let stream = try LiveOpusStream()
        let pieces = stream.decode(Array(packets[..<10])) + stream.decode(Array(packets[10..<11])) + stream.decode(Array(packets[11...]))
        XCTAssertEqual(pieces, try OpusDecoder.decode(packets: packets))
    }

    func testADamagedPacketGivesSilence() throws {
        let good = try PageFixtures.encodedPackets(frameSizes: [320])
        let samples = try LiveOpusStream().decode([Data([0xFF, 0xFF, 0xFF]), Data(), Data(count: 5_000)] + good)
        XCTAssertEqual(samples.count, 4 * 320)
        XCTAssertEqual(Array(samples[..<960]), Array(repeating: 0, count: 960))
        XCTAssertTrue(samples[960...].contains { $0 != 0 })
    }
}
