import Domain
import Foundation
import XCTest
@testable import PendantKit

/// The whole way of live audio, without the Pendant and without Apple's engine: made-up pages, the sender of the iPhone, a
/// real server, the hub and the text on the disk.
@MainActor
final class LiveEndToEndTests: XCTestCase {
    private final class Clock: @unchecked Sendable { var now = Date(timeIntervalSince1970: 1_800_000_000) }
    private final class Network: @unchecked Sendable { var isThere = true }
    private let key = String(repeating: "a", count: 64)
    private let begin = Date(timeIntervalSince1970: 1_800_000_000)

    static func page(_ index: Int, at time: Date, packets: [Data]) -> PendantPageIngestion {
        let chunks = packets.map { packet in
            FlashPageChunk(timeOffset: nil, audioData: FlashPageAudio(
                pcmOmni: nil, pcmDirectional: nil, pcmBeamforming: nil, codecBeamforming: packet, codecManualBeamforming: nil, pcmManualBeamforming: nil,
                didStartRecording: nil, didStopRecording: nil, codecType: 1, numFrames: 1, degreeArrival: nil, hasEncryptedCodecPayload: false))
        }
        let id = PendantPageIdentity(deviceID: "dev", sessionID: "1", runID: "1", sequence: index, pageIndex: index)
        return PendantPageIngestion(
            result: .stored(PendantPageRecord(identity: id, rawPageHash: "\(index)", receivedAt: time, state: .received, verification: .pending)),
            storageBuffer: PendantStorageBuffer(ingestType: nil, session: 1, run: 1, sequence: UInt64(index), pageIndex: UInt64(index), flashPage: Data([1]), pageError: nil),
            summary: FlashPageSummary(timestamp: UInt64((time.timeIntervalSince1970 * 1_000).rounded()), bootUptime: nil, chunks: chunks), arrivedHash: "\(index)")
    }

    static func post(_ body: LiveRequest, to url: URL, key: String) async -> LiveSender.Reply {
        var request = URLRequest(url: url, timeoutInterval: 5)
        request.httpMethod = "POST"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        guard let data = try? PhoneLink.encoder.encode(body), let (answer, response) = try? await URLSession.shared.upload(for: request, from: data) else { return .failed }
        switch (response as? HTTPURLResponse)?.statusCode {
        case 200: return (try? PhoneLink.decoder.decode(LiveAnswer.self, from: answer)).map { .taken($0) } ?? .failed
        case 404: return .notFound
        default: return .failed
        }
    }

    func testTheWholeWayWithACutOfTheNetwork() async throws {
        let root = try PageFixtures.makeRoot("LiveEndToEnd")
        defer { try? FileManager.default.removeItem(at: root) }
        let hub = LiveHub(), clock = Clock(), network = Network(), key = key
        let scribe = LiveScribe(store: LiveTextStore(libraryFolder: root), transcriber: FalseTranscriber()) { [LiveRecognizer(locale: "mul-IN", languages: ["en", "hi"])] }
        let scribing = Task { for await event in hub.events { await scribe.handle(event) } }
        defer { scribing.cancel() }
        struct NotUsed: Error {}
        let handlers = PhoneLinkHandlers(
            hello: { throw NotUsed() }, pages: { _ in throw NotUsed() }, library: { _ in throw NotUsed() }, audio: { _ in nil }, changes: { _ in [] }, log: { _ in },
            contact: {}, live: { await hub.receive($0, now: clock.now) })
        let server = PhoneLinkServer(port: 0, key: key, handlers: handlers, address: { "127.0.0.1" }, allowsPeer: { _ in true })
        await server.start()
        var port = 0
        for _ in 0..<500 where port == 0 {
            if case .listening(_, let found) = await server.state { port = found } else { try await Task.sleep(for: .milliseconds(10)) }
        }
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/v1/live"))
        let sender = LiveSender { request in network.isThere ? await Self.post(request, to: url, key: key) : .failed }

        let packets = try PageFixtures.encodedPackets(frameSizes: Array(repeating: 320, count: 75))
        var source = PendantStreamSource()
        sender.start(now: clock.now)
        // The network is away for 75 seconds, and 60 seconds of audio wait at most.
        for index in 0..<70 {
            let start = begin.addingTimeInterval(Double(index) * 1.5)
            clock.now = start.addingTimeInterval(2)
            network.isThere = !(10..<60).contains(index)
            sender.take(source.take(Self.page(index, at: start, packets: packets), now: clock.now), now: clock.now)
            await sender.tick(now: clock.now)
            await hub.tick(now: clock.now)
            if index == 9 { XCTAssertEqual(sender.state, .live) }
            if index == 59 { XCTAssertEqual(sender.state, .macDoesNotAnswer) }
        }
        clock.now = clock.now.addingTimeInterval(5)
        await sender.tick(now: clock.now)
        await hub.tick(now: clock.now)
        await sender.stop(now: clock.now)
        for _ in 0..<500 where scribe.earlier.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        await server.stop()

        let session = try XCTUnwrap(scribe.earlier.first)
        let gaps = session.lines.filter(\.isGap)
        XCTAssertEqual(gaps.count, 1)
        XCTAssertEqual(gaps.first?.start.timeIntervalSince(begin) ?? 0, 15, accuracy: 0.3, "the first page of the cut")
        XCTAssertEqual(session.lines.map(\.start), session.lines.map(\.start).sorted())
        let words = session.lines.flatMap { $0.text.split(separator: " ") }.map(String.init)
        XCTAssertEqual(words, words.indices.map { "w\($0)" }, "in order, and none two times")
        let lost = (gaps.first.map { $0.end.timeIntervalSince($0.start) } ?? 0) / 1.5
        XCTAssertEqual(Double(words.count) + lost, 70, accuracy: 0.3, "each page is a word or in the gap")
        XCTAssertGreaterThan(words.count, 55)
        XCTAssertNotNil(session.end)
    }
}
