import Domain
import Foundation
import XCTest
@testable import PendantKit

final class PendantStreamSourceTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    /// A page of 40 ms: two packets of 20 ms.
    private func page(_ index: Int, at time: Date?, run: UInt64 = 1, encrypted: Bool = false, silent: Bool = false) throws -> PendantPageIngestion {
        let packets = silent ? [] : try PageFixtures.encodedPackets(frameSizes: [320, 320])
        let audio = packets.map { packet in
            FlashPageAudio(pcmOmni: nil, pcmDirectional: nil, pcmBeamforming: nil, codecBeamforming: packet, codecManualBeamforming: nil,
                           pcmManualBeamforming: nil, didStartRecording: nil, didStopRecording: nil, codecType: 1, numFrames: 1,
                           degreeArrival: nil, hasEncryptedCodecPayload: encrypted)
        }
        let summary = FlashPageSummary(timestamp: time.map { UInt64($0.timeIntervalSince1970 * 1_000) }, bootUptime: nil,
                                       chunks: audio.map { FlashPageChunk(timeOffset: nil, audioData: $0) })
        let id = PendantPageIdentity(deviceID: "dev", sessionID: "1", runID: "\(run)", sequence: index, pageIndex: index)
        let record = PendantPageRecord(identity: id, rawPageHash: "\(index)", receivedAt: start, state: .received, verification: .pending)
        let buffer = PendantStorageBuffer(ingestType: nil, session: 1, run: run, sequence: UInt64(index), pageIndex: UInt64(index), flashPage: Data([1]), pageError: nil)
        return PendantPageIngestion(result: .stored(record), storageBuffer: buffer, summary: summary, arrivedHash: "\(index)")
    }

    func testANewPageGivesItsPackets() throws {
        var source = PendantStreamSource()
        XCTAssertEqual(source.name, "limitless-pendant")
        guard case .chunk(let chunk) = source.take(try page(7, at: start), now: start.addingTimeInterval(2)) else { return XCTFail() }
        XCTAssertEqual(chunk, LiveChunk(number: 7, previous: 6, start: start, samples: 640, packets: try PageFixtures.encodedPackets(frameSizes: [320, 320])))
    }

    func testAPageOf30SecondsAgoIsOlder() throws {
        var source = PendantStreamSource()
        let end = start.addingTimeInterval(0.04)
        guard case .chunk = source.take(try page(1, at: start), now: end.addingTimeInterval(29.9)) else { return XCTFail() }
        XCTAssertEqual(source.take(try page(2, at: start), now: end.addingTimeInterval(30)), .older(seconds: 30))
        XCTAssertEqual(source.take(try page(3, at: start), now: end.addingTimeInterval(720)), .older(seconds: 720))
    }

    /// The iPhone was locked, or the connection was away: what people said since "Go live" still gets its text.
    func testSoundFromAfterTheStartIsNeverTooOld() throws {
        var source = PendantStreamSource(since: start)
        XCTAssertEqual(source.take(try page(1, at: start.addingTimeInterval(-10)), now: start.addingTimeInterval(300)), .older(seconds: 309))
        guard case .chunk(let chunk) = source.take(try page(2, at: start), now: start.addingTimeInterval(300)) else { return XCTFail() }
        XCTAssertEqual(chunk.number, 2)
        XCTAssertEqual(source.take(try page(2, at: start), now: start.addingTimeInterval(301)), .nothing)
    }

    func testTheSamePageAgainGivesNothing() throws {
        var source = PendantStreamSource()
        guard case .chunk = source.take(try page(7, at: start), now: start) else { return XCTFail() }
        XCTAssertEqual(source.take(try page(7, at: start), now: start), .nothing)
    }

    func testAnEncryptedPageGivesNothing() throws {
        var source = PendantStreamSource()
        XCTAssertEqual(source.take(try page(7, at: start, encrypted: true), now: start), .nothing)
    }

    func testASilentPageGivesNothing() throws {
        var source = PendantStreamSource()
        XCTAssertEqual(source.take(try page(7, at: start, silent: true), now: start), .nothing)
    }

    func testAPageWithoutTimeOrFromTheFutureIsAWrongClock() throws {
        var source = PendantStreamSource()
        XCTAssertEqual(source.take(try page(1, at: nil), now: start), .wrongClock)
        XCTAssertEqual(source.take(try page(2, at: start.addingTimeInterval(61)), now: start), .wrongClock)
        guard case .chunk = source.take(try page(3, at: start.addingTimeInterval(59)), now: start) else { return XCTFail("a small difference between the clocks is normal") }
    }

    /// New pages keep the same age when the clock is behind. In a real catch-up the age falls quickly.
    func testAClockThatIsBehindIsAWrongClock() throws {
        var source = PendantStreamSource()
        var last = PendantStreamSource.Result.nothing
        for index in 0..<45 {
            let now = start.addingTimeInterval(Double(index) * 1.5)
            last = source.take(try page(index, at: now.addingTimeInterval(-300)), now: now)
            if index == 10 { XCTAssertEqual(last, .older(seconds: 299), "nobody can know it yet") }
        }
        XCTAssertEqual(last, .wrongClock)
    }

    func testALongCatchUpIsNotAWrongClock() throws {
        var source = PendantStreamSource()
        for index in 0..<400 {
            let now = start.addingTimeInterval(Double(index) * 0.25)
            guard case .older = source.take(try page(index, at: start.addingTimeInterval(-3_600 + Double(index) * 1.5)), now: now) else { return XCTFail("\(index)") }
        }
    }

    func testAClockThatWasNeverSetIsAWrongClock() throws {
        var source = PendantStreamSource()
        XCTAssertEqual(source.take(try page(1, at: Date(timeIntervalSince1970: 5_000)), now: start), .wrongClock)
    }

    /// The Mac must know if audio is missing, or if the Pendant only wrote pages without sound.
    func testAChunkNamesTheLastPageThatHadAudio() throws {
        func previous(_ source: inout PendantStreamSource, _ page: PendantPageIngestion, now: Date? = nil) -> Int? {
            guard case .chunk(let chunk) = source.take(page, now: now ?? start) else { return nil }
            return chunk.previous
        }
        var source = PendantStreamSource()
        XCTAssertEqual(previous(&source, try page(7, at: start)), 6, "page 6 was never seen")
        _ = source.take(try page(8, at: start, silent: true), now: start)
        _ = source.take(try page(9, at: start, silent: true), now: start)
        XCTAssertEqual(previous(&source, try page(10, at: start)), 7, "8 and 9 had no sound")
        _ = source.take(try page(11, at: start, encrypted: true), now: start)
        XCTAssertEqual(previous(&source, try page(12, at: start)), 11, "the sound of 11 is missing")
        _ = source.take(try page(13, at: start.addingTimeInterval(-100)), now: start)
        XCTAssertEqual(previous(&source, try page(14, at: start)), 13, "13 was too old to send")
        XCTAssertEqual(previous(&source, try page(16, at: start)), 15, "15 did not come")
    }

    /// The Pendant leaves out the time of a page now and then. Then the page goes on where the one before it ended.
    func testAPageWithoutTimeFollowsThePageBeforeIt() throws {
        var source = PendantStreamSource()
        _ = source.take(try page(7, at: start), now: start)
        guard case .chunk(let next) = source.take(try page(8, at: nil), now: start) else { return XCTFail() }
        XCTAssertEqual(next.start.timeIntervalSince(start), 0.04, accuracy: 0.0001)
        XCTAssertEqual(source.take(try page(9, at: nil, run: 2), now: start), .wrongClock, "another burst")
        XCTAssertEqual(source.take(try page(11, at: nil), now: start), .wrongClock, "a page is missing between them")
    }
}
