import Domain
import Foundation
import XCTest

final class LiveStreamTests: XCTestCase {
    private func chunk(_ number: Int = 7, packets: [Data] = [Data([0xF8])]) -> LiveChunk {
        LiveChunk(number: number, previous: number - 1, start: Date(timeIntervalSince1970: 1_800_000_000.25), samples: 320, packets: packets)
    }

    private func request(codec: String = LiveRequest.opus, older: Int? = nil, chunks: [LiveChunk]) -> LiveRequest {
        LiveRequest(session: UUID(uuidString: "11111111-2222-3333-4444-555555555555")!, source: "limitless-pendant", codec: codec, state: .live, olderSeconds: older, chunks: chunks)
    }

    func testRequestSurvivesJSON() throws {
        let sent = request(older: 720, chunks: [chunk(), chunk(8)])
        XCTAssertEqual(try PhoneLink.decoder.decode(LiveRequest.self, from: PhoneLink.encoder.encode(sent)), sent)
        XCTAssertEqual(sent.codec, "opus-16k-mono")
        let answer = LiveAnswer(taken: 8, stop: true)
        XCTAssertEqual(try PhoneLink.decoder.decode(LiveAnswer.self, from: PhoneLink.encoder.encode(answer)), answer)
    }

    private func json(state: String) -> Data {
        Data(#"{"session":"11111111-2222-3333-4444-555555555555","source":"limitless-pendant","codec":"opus-16k-mono","state":"\#(state)","chunks":[],"later":1}"#.utf8)
    }

    func testAnUnknownFieldIsIgnored() throws {
        XCTAssertEqual(try PhoneLink.decoder.decode(LiveRequest.self, from: json(state: "catchingUp")).state, .catchingUp)
    }

    func testAnUnknownStateIsRefused() {
        XCTAssertThrowsError(try PhoneLink.decoder.decode(LiveRequest.self, from: json(state: "dancing")))
    }

    func testInvalidRequests() {
        XCTAssertTrue(request(chunks: []).isValid, "a request without audio tells the state")
        XCTAssertTrue(request(chunks: (0..<20).map { chunk($0) }).isValid)
        XCTAssertFalse(request(chunks: (0..<21).map { chunk($0) }).isValid, "too many chunks")
        XCTAssertFalse(request(codec: "pcm", chunks: []).isValid, "another codec")
        XCTAssertFalse(request(chunks: [chunk(-1)]).isValid, "a negative number")
        XCTAssertTrue(request(chunks: [chunk(packets: [Data(count: 1_275)])]).isValid)
        XCTAssertFalse(request(chunks: [chunk(packets: [Data(count: 1_276)])]).isValid, "no Opus packet is so large")
        XCTAssertFalse(request(older: -1, chunks: []).isValid)
        XCTAssertFalse(request(chunks: [LiveChunk(number: 5, previous: 5, start: .now, samples: 320, packets: [])]).isValid, "it cannot follow itself")
    }

    /// Times and lengths go into dates and arrays on the Mac, so absurd ones must stop here.
    func testAbsurdTimesAndLengthsAreInvalid() {
        for samples in [-1, 0, 16_000 * 60 + 1] {
            XCTAssertFalse(request(chunks: [LiveChunk(number: 1, previous: 0, start: .now, samples: samples, packets: [Data([0xF8])])]).isValid, "\(samples)")
        }
        XCTAssertFalse(request(chunks: [LiveChunk(number: 1, previous: 0, start: Date(timeIntervalSince1970: 1e300), samples: 320, packets: [])]).isValid)
    }
}
