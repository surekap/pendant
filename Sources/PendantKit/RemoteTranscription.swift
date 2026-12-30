import Domain
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// What an online speech-to-text service returned. `speakers` is nil when it did not label voices.
public struct RemoteTranscription: Equatable, Sendable {
    public let segments: [TranscriptSegment]
    public let language: String?
    public let speakers: [SpeakerSpan]?

    public init(segments: [TranscriptSegment], language: String?, speakers: [SpeakerSpan]?) {
        self.segments = segments
        self.language = language
        self.speakers = speakers
    }
}

public enum RemoteTranscriptionError: Error, Equatable, Sendable, LocalizedError {
    case invalidEndpoint
    case prohibitedEndpoint
    case unreadableAudio
    case unauthorized
    case rejected(status: Int, message: String)
    case rateLimited
    case serverFailure(Int)
    case transportFailed(String)
    case malformedResponse

    public var errorDescription: String? {
        switch self {
        case .invalidEndpoint: "The transcription address is not allowed (HTTPS is required)."
        case .prohibitedEndpoint: "The transcription address is not allowed."
        case .unreadableAudio: "The audio file could not be read."
        case .unauthorized: "The transcription service refused the API key."
        case .rejected(let status, let message): "The transcription service rejected the audio (\(status)): \(message)"
        case .rateLimited: "The transcription service is busy (too many requests). Try again later."
        case .serverFailure(let status): "The transcription service failed (\(status))."
        case .transportFailed(let reason): "Could not reach the transcription service: \(reason)"
        case .malformedResponse: "The transcription service sent a reply this app does not understand."
        }
    }
}

/// An online speech-to-text service. Audio leaves the Mac, so callers only use one after the user agreed to that.
public protocol RemoteTranscriber: Sendable {
    /// Transcribes `wav` from `start` seconds on; times in the result are seconds into the whole file.
    /// `language` is a language code when known, nil to let the service detect it. `progress` reports 0...1.
    func transcribe(wav: URL, from start: TimeInterval, language: String?, progress: @escaping @Sendable (Double) -> Void) async throws -> RemoteTranscription
}

/// Sends a file as the body of a request. Separate from the text transport because audio can be hundreds of MB.
public protocol UploadTransport: Sendable {
    func upload(_ request: URLRequest, fromFile file: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> (Data, HTTPURLResponse)
}

private final class UploadDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let progress: @Sendable (Double) -> Void
    init(progress: @escaping @Sendable (Double) -> Void) { self.progress = progress }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        guard totalBytesExpectedToSend > 0 else { return }
        progress(Double(totalBytesSent) / Double(totalBytesExpectedToSend))
    }
}

public struct URLSessionUploadTransport: UploadTransport {
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 1_800   // a long recording takes a while to transcribe
        return URLSession(configuration: configuration)
    }()

    public init() {}

    public func upload(_ request: URLRequest, fromFile file: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await Self.session.upload(for: request, fromFile: file, delegate: UploadDelegate(progress: progress))
        guard let http = response as? HTTPURLResponse else { throw RemoteTranscriptionError.transportFailed("no HTTP response") }
        return (data, http)
    }
}

/// A part of a mono 16-bit WAV as a file of its own.
enum WAVSlicer {
    /// Writes `source` from `start` seconds to the end into `destination`. Returns false when there is nothing there.
    static func writeTail(of source: URL, from start: TimeInterval, to destination: URL) throws -> Bool {
        try write(source, from: start, to: .infinity, into: destination)
    }

    /// Writes `source` from `start` to `end` seconds into `destination`. Returns false when there is nothing there.
    static func write(_ source: URL, from start: TimeInterval, to end: TimeInterval, into destination: URL) throws -> Bool {
        let file = try Data(contentsOf: source, options: .alwaysMapped)
        guard let layout = WhisperLanguageDetector.pcm16Layout(of: file) else { throw RemoteTranscriptionError.unreadableAudio }
        let first = min(layout.sampleCount, max(0, Int(start * Double(layout.sampleRate))))
        let last = end * Double(layout.sampleRate) < Double(layout.sampleCount) ? Int(end * Double(layout.sampleRate)) : layout.sampleCount
        let bytes = (last - first) * 2
        guard bytes > 0 else { return false }
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let handle = try FileHandle(forWritingTo: destination)
        defer { try? handle.close() }
        try handle.write(contentsOf: WhisperLanguageDetector.wavHeader(byteCount: bytes, sampleRate: layout.sampleRate))
        var offset = layout.dataOffset + first * 2
        let endOffset = offset + bytes
        let step = 4 * 1_024 * 1_024
        while offset < endOffset {
            let next = min(endOffset, offset + step)
            try handle.write(contentsOf: file[offset..<next])
            offset = next
        }
        return true
    }
}

/// ElevenLabs Scribe: one request per file, words with times and, with `diarize`, a speaker for each word.
public struct ElevenLabsTranscriber: RemoteTranscriber {
    /// A job retains exactly the saved credential and model the owner authorized.
    public struct Permission: Equatable, Sendable {
        public let key: String
        public let model: String

        public init?(online: Bool, acknowledged: Bool, savedKey: String, model: String) {
            let key = savedKey.trimmingCharacters(in: .whitespacesAndNewlines)
            guard online, acknowledged, !key.isEmpty, !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            self.key = key
            self.model = model
        }

        public func require(_ current: Permission?) throws {
            guard self == current else { throw RecordingAccess.Denied.provider }
        }
    }

    public static let defaultEndpoint = URL(string: "https://api.elevenlabs.io/v1/speech-to-text")!
    public static let defaultModel = "scribe_v3"

    private let apiKey: String
    private let model: String
    private let endpoint: URL
    private var beforeSend: SendCheck = {}

    public func checking(_ check: @escaping SendCheck) -> Self {
        var copy = self
        copy.beforeSend = {
            try await beforeSend()
            try await check()
        }
        return copy
    }

    private let transport: any UploadTransport
    private let retryDelays: [TimeInterval]
    private let pause: @Sendable (TimeInterval) async -> Void

    public init(
        apiKey: String, model: String = ElevenLabsTranscriber.defaultModel,
        endpoint: URL = ElevenLabsTranscriber.defaultEndpoint,
        transport: any UploadTransport = URLSessionUploadTransport(),
        retryDelays: [TimeInterval] = [2, 8],
        pause: @escaping @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }
    ) {
        self.apiKey = apiKey
        self.model = model
        self.endpoint = endpoint
        self.transport = transport
        self.retryDelays = retryDelays
        self.pause = pause
    }

    public func transcribe(wav: URL, from start: TimeInterval, language: String?, progress: @escaping @Sendable (Double) -> Void) async throws -> RemoteTranscription {
        switch EndpointPolicy.check(endpoint) {
        case .allowed: break
        case .invalid: throw RemoteTranscriptionError.invalidEndpoint
        case .prohibited: throw RemoteTranscriptionError.prohibitedEndpoint
        }
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("lesslimitless-upload-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }

        var audio = wav
        var offset: TimeInterval = 0
        if start > 0.5 {
            let tail = work.appendingPathComponent("tail.wav")
            guard try WAVSlicer.writeTail(of: wav, from: start, to: tail) else {
                return RemoteTranscription(segments: [], language: language, speakers: nil)
            }
            audio = tail
            offset = start
        }
        let boundary = "LessLimitless-\(UUID().uuidString)"
        let body = work.appendingPathComponent("body")
        try Self.writeMultipart(boundary: boundary, to: body, audio: audio, fields: [
            ("model_id", model), ("diarize", "true"), ("timestamps_granularity", "word")
        ] + (language.map { [("language_code", $0)] } ?? []))

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "xi-api-key")

        let data = try await send(request, file: body, progress: progress)
        progress(1)
        return try Self.parse(data, offset: offset)
    }

    private func send(_ request: URLRequest, file: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> Data {
        var attempt = 0
        while true {
            try await beforeSend()
            let failure: RemoteTranscriptionError
            do {
                // Uploading is most of the wait; keep the last bit for the service's own work.
                let (data, response) = try await transport.upload(request, fromFile: file, progress: { progress($0 * 0.9) })
                switch response.statusCode {
                case 200..<300: return data
                case 401, 403: throw RemoteTranscriptionError.unauthorized
                case 429: failure = .rateLimited
                case 500...: failure = .serverFailure(response.statusCode)
                default: throw RemoteTranscriptionError.rejected(status: response.statusCode, message: Self.message(in: data))
                }
            } catch let error as RemoteTranscriptionError {
                guard error == .rateLimited || { if case .serverFailure = error { return true } else { return false } }() else { throw error }
                failure = error
            } catch {
                failure = .transportFailed(error.localizedDescription)
            }
            guard attempt < retryDelays.count else { throw failure }
            await pause(retryDelays[attempt])
            attempt += 1
        }
    }

    /// The service's own explanation, kept short and without anything that could be the key.
    private static func message(in data: Data) -> String {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return "no details" }
        let detail = object["detail"]
        if let text = detail as? String { return String(text.prefix(200)) }
        if let nested = detail as? [String: Any], let text = nested["message"] as? String { return String(text.prefix(200)) }
        return "no details"
    }

    private static func writeMultipart(boundary: String, to destination: URL, audio: URL, fields: [(String, String)]) throws {
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let out = try FileHandle(forWritingTo: destination)
        defer { try? out.close() }
        for (name, value) in fields {
            try out.write(contentsOf: Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        try out.write(contentsOf: Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8))
        let input = try FileHandle(forReadingFrom: audio)
        defer { try? input.close() }
        while let chunk = try input.read(upToCount: 4 * 1_024 * 1_024), !chunk.isEmpty { try out.write(contentsOf: chunk) }
        try out.write(contentsOf: Data("\r\n--\(boundary)--\r\n".utf8))
    }

    /// Words become lines the way local whisper's lines read, and a change of speaker always starts a new line.
    static func parse(_ data: Data, offset: TimeInterval) throws -> RemoteTranscription {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawWords = root["words"] as? [[String: Any]] else { throw RemoteTranscriptionError.malformedResponse }
        struct Spoken { var word: TimedWord; var speaker: String? }
        let words: [Spoken] = rawWords.compactMap { item in
            guard (item["type"] as? String) == "word", let text = item["text"] as? String,
                  let start = (item["start"] as? NSNumber)?.doubleValue, let end = (item["end"] as? NSNumber)?.doubleValue, end >= start,
                  !text.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
            return Spoken(word: TimedWord(word: text, start: start + offset, end: end + offset), speaker: item["speaker_id"] as? String)
        }
        var segments: [TranscriptSegment] = []
        var spans: [SpeakerSpan] = []
        var run: [Spoken] = []
        func flush() {
            guard let first = run.first, let last = run.last else { return }
            segments += TranscriptSegment.segments(fromWords: run.map(\.word), maximumGap: 2)
            if let speaker = first.speaker { spans.append(SpeakerSpan(id: speaker, start: first.word.start, end: last.word.end)) }
            run = []
        }
        for spoken in words {
            if let previous = run.last, previous.speaker != spoken.speaker { flush() }
            run.append(spoken)
        }
        flush()
        return RemoteTranscription(segments: segments, language: (root["language_code"] as? String).map(Self.twoLetterLanguage), speakers: spans.isEmpty ? nil : spans)
    }

    /// ElevenLabs answers with ISO 639-3 ("swe"); the app uses the two-letter codes whisper uses ("sv").
    static func twoLetterLanguage(_ code: String) -> String {
        #if canImport(Darwin)
        if code.count == 3, let short = Locale.LanguageCode(code).identifier(.alpha2) { return short }
        #endif
        return code
    }
}
