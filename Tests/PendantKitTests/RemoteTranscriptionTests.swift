import Domain
import Foundation
import XCTest
@testable import PendantKit

private actor MockUpload: UploadTransport {
    struct Seen { let request: URLRequest; let body: Data }
    var seen: [Seen] = []
    private var replies: [(Int, String)]
    init(_ replies: [(Int, String)]) { self.replies = replies }

    func upload(_ request: URLRequest, fromFile file: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> (Data, HTTPURLResponse) {
        seen.append(Seen(request: request, body: try Data(contentsOf: file)))
        let (status, json) = replies.isEmpty ? (200, "{}") : replies.removeFirst()
        return (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}

final class RemoteTranscriptionTests: XCTestCase {
    private let reply = """
    {"language_code":"swe","text":"Hej Erik. Det går bra.","words":[
     {"text":"Hej","type":"word","start":0.5,"end":0.8,"speaker_id":"speaker_0"},
     {"text":" ","type":"spacing","start":0.8,"end":0.9,"speaker_id":"speaker_0"},
     {"text":"Erik.","type":"word","start":0.9,"end":1.4,"speaker_id":"speaker_0"},
     {"text":"(skratt)","type":"audio_event","start":1.5,"end":1.9,"speaker_id":"speaker_1"},
     {"text":"Det","type":"word","start":2.0,"end":2.2,"speaker_id":"speaker_1"},
     {"text":"går","type":"word","start":2.2,"end":2.4,"speaker_id":"speaker_1"},
     {"text":"bra.","type":"word","start":2.4,"end":2.8,"speaker_id":"speaker_1"}]}
    """

    /// A mono 16 kHz WAV of `seconds` seconds whose samples count up, so a slice can be told apart.
    private func makeWAV(seconds: Int) throws -> URL {
        let samples = (0..<(16_000 * seconds)).map { Int16(truncatingIfNeeded: $0) }
        let pcm = samples.withUnsafeBufferPointer { Data(buffer: $0) }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("remote-\(UUID().uuidString).wav")
        try WhisperLanguageDetector.wavFile(pcm16: pcm, sampleRate: 16_000).write(to: url)
        return url
    }

    private func transcriber(_ mock: MockUpload, key: String = "sk-secret", endpoint: URL = ElevenLabsTranscriber.defaultEndpoint) -> ElevenLabsTranscriber {
        ElevenLabsTranscriber(apiKey: key, endpoint: endpoint, transport: mock, retryDelays: [0, 0], pause: { _ in })
    }

    func testSwitchToLocalOrRevokedConsentStopsQueuedAudio() async throws {
        typealias Permission = ElevenLabsTranscriber.Permission
        let queued = try XCTUnwrap(Permission(online: true, acknowledged: true, savedKey: "test", model: "m"))
        let wav = try makeWAV(seconds: 1)
        defer { try? FileManager.default.removeItem(at: wav) }
        let mock = MockUpload([(200, reply)])
        for current in [
            Permission(online: false, acknowledged: true, savedKey: "test", model: "m"),
            Permission(online: true, acknowledged: false, savedKey: "test", model: "m"),
            Permission(online: true, acknowledged: true, savedKey: "other", model: "m"),
            Permission(online: true, acknowledged: true, savedKey: "test", model: "other")
        ] {
            let service = transcriber(mock).checking { try queued.require(current) }
            do {
                _ = try await service.transcribe(wav: wav, from: 0, language: nil, progress: { _ in })
                XCTFail("Stale provider job")
            } catch RecordingAccess.Denied.provider {}
        }
        let sent = await mock.seen.count
        XCTAssertEqual(sent, 0)
    }

    func testPrivateBeforeDispatchAndBeforeRetryStopsUploads() async throws {
        let wav = try makeWAV(seconds: 1)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: wav); try? FileManager.default.removeItem(at: root) }
        let store = try LocalLibraryStore(rootURL: root), access = RecordingAccess(root: root)
        let row = LibraryRecording(title: "Queued", source: .imported, mediaRelativePath: "audio.wav")
        try await store.create(row)
        let mock = MockUpload([(503, ""), (200, reply)])
        let service = ElevenLabsTranscriber(apiKey: "test", transport: mock, retryDelays: [0], pause: { _ in
            _ = try? await store.update(id: row.id) { $0.setPrivate(true) }
        }).checking { try access.require([row]) }
        for isPrivate in [true, false] {
            try await store.update(id: row.id) { $0.setPrivate(isPrivate) }
            do {
                _ = try await service.transcribe(wav: wav, from: 0, language: nil, progress: { _ in })
                XCTFail("Recording became private")
            } catch RecordingAccess.Denied.recording {}
            let sent = await mock.seen.count
            XCTAssertEqual(sent, isPrivate ? 0 : 1)
        }
    }

    func testRequestCarriesKeyFieldsAndAudioButNotTheKeyInTheBody() async throws {
        let wav = try makeWAV(seconds: 2); defer { try? FileManager.default.removeItem(at: wav) }
        let mock = MockUpload([(200, reply)])
        _ = try await transcriber(mock).transcribe(wav: wav, from: 0, language: "sv", progress: { _ in })
        let seen = await mock.seen[0]
        XCTAssertEqual(seen.request.value(forHTTPHeaderField: "xi-api-key"), "sk-secret")
        XCTAssertTrue(seen.request.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("multipart/form-data; boundary=") == true)
        let text = String(decoding: seen.body, as: UTF8.self)
        for field in ["model_id\"\r\n\r\nscribe_v3", "diarize\"\r\n\r\ntrue", "timestamps_granularity\"\r\n\r\nword", "language_code\"\r\n\r\nsv"] {
            XCTAssertTrue(text.contains(field), field)
        }
        XCTAssertFalse(text.contains("sk-secret"))
        XCTAssertGreaterThan(seen.body.count, 64_000, "the whole 2 s of audio is in the body")
    }

    func testWordsBecomeLinesAtSpeakerChangesAndSpeakersAreReported() async throws {
        let wav = try makeWAV(seconds: 1); defer { try? FileManager.default.removeItem(at: wav) }
        let result = try await transcriber(MockUpload([(200, reply)])).transcribe(wav: wav, from: 0, language: nil, progress: { _ in })
        XCTAssertEqual(result.language, "sv")
        XCTAssertEqual(result.segments.map(\.text), ["Hej Erik.", "Det går bra."], "the audio event and the spacing are dropped")
        XCTAssertEqual(result.speakers, [SpeakerSpan(id: "speaker_0", start: 0.5, end: 1.4), SpeakerSpan(id: "speaker_1", start: 2.0, end: 2.8)])
    }

    func testAContinuationSendsOnlyTheTailAndAddsItsStartToEveryTime() async throws {
        let wav = try makeWAV(seconds: 4); defer { try? FileManager.default.removeItem(at: wav) }
        let mock = MockUpload([(200, reply)])
        let result = try await transcriber(mock).transcribe(wav: wav, from: 2, language: nil, progress: { _ in })
        XCTAssertEqual(result.segments.first?.startTime ?? 0, 2.5, accuracy: 0.001)
        let body = await mock.seen[0].body
        XCTAssertLessThan(body.count, 16_000 * 2 * 3, "about 2 s of audio, not 4")
        XCTAssertGreaterThan(body.count, 16_000 * 2 * 2 - 1_000)
    }

    func testTailSliceIsTheRightSamplesWithAValidHeader() throws {
        let wav = try makeWAV(seconds: 3); defer { try? FileManager.default.removeItem(at: wav) }
        let tail = FileManager.default.temporaryDirectory.appendingPathComponent("tail-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: tail) }
        XCTAssertTrue(try WAVSlicer.writeTail(of: wav, from: 1, to: tail))
        let data = try Data(contentsOf: tail)
        let layout = try XCTUnwrap(WhisperLanguageDetector.pcm16Layout(of: data))
        XCTAssertEqual(layout.sampleCount, 32_000)
        let first = Int16(data[layout.dataOffset]) | Int16(data[layout.dataOffset + 1]) << 8
        XCTAssertEqual(first, Int16(truncatingIfNeeded: 16_000))
        XCTAssertFalse(try WAVSlicer.writeTail(of: wav, from: 3, to: tail.appendingPathExtension("x")), "nothing after the end")
    }

    func testBusyServiceIsRetriedAndABadKeyIsNot() async throws {
        let wav = try makeWAV(seconds: 1); defer { try? FileManager.default.removeItem(at: wav) }
        let busy = MockUpload([(429, "{}"), (503, "{}"), (200, reply)])
        let result = try await transcriber(busy).transcribe(wav: wav, from: 0, language: nil, progress: { _ in })
        XCTAssertEqual(result.segments.count, 2)
        let attempts = await busy.seen.count
        XCTAssertEqual(attempts, 3)

        let denied = MockUpload([(401, "{}"), (200, reply)])
        do { _ = try await transcriber(denied).transcribe(wav: wav, from: 0, language: nil, progress: { _ in }); XCTFail() }
        catch { XCTAssertEqual(error as? RemoteTranscriptionError, .unauthorized) }
        let tries = await denied.seen.count
        XCTAssertEqual(tries, 1)
    }

    func testARejectedFileExplainsWhyWithoutTheKey() async throws {
        let wav = try makeWAV(seconds: 1); defer { try? FileManager.default.removeItem(at: wav) }
        let mock = MockUpload([(422, #"{"detail":{"status":"invalid","message":"audio too short"}}"#)])
        do { _ = try await transcriber(mock).transcribe(wav: wav, from: 0, language: nil, progress: { _ in }); XCTFail() }
        catch {
            XCTAssertEqual(error as? RemoteTranscriptionError, .rejected(status: 422, message: "audio too short"))
            XCTAssertFalse((error.localizedDescription).contains("sk-secret"))
        }
    }

    func testOnlyHTTPSAndNeverALimitlessHost() async throws {
        let wav = try makeWAV(seconds: 1); defer { try? FileManager.default.removeItem(at: wav) }
        let mock = MockUpload([])
        for (address, expected) in [("http://example.com/v1", RemoteTranscriptionError.invalidEndpoint),
                                    ("https://api.limitless.ai/v1", RemoteTranscriptionError.prohibitedEndpoint)] {
            do { _ = try await transcriber(mock, endpoint: URL(string: address)!).transcribe(wav: wav, from: 0, language: nil, progress: { _ in }); XCTFail() }
            catch { XCTAssertEqual(error as? RemoteTranscriptionError, expected) }
        }
        let sent = await mock.seen.count
        XCTAssertEqual(sent, 0, "nothing is uploaded to a refused address")
    }
}
