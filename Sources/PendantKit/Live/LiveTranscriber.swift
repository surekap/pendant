import Foundation

/// Times are seconds since the start of the session.
public struct LiveWord: Equatable, Sendable {
    public let text: String
    public let start: TimeInterval
    public let end: TimeInterval
    public let confidence: Double

    public init(text: String, start: TimeInterval, end: TimeInterval, confidence: Double) {
        (self.text, self.start, self.end, self.confidence) = (text, start, end, confidence)
    }
}

/// What a recognizer says about the sound up to `end`. Text that is not final replaces the last such text.
public struct LivePiece: Sendable {
    public let recognizer: LiveRecognizer
    public let words: [LiveWord]
    public let end: TimeInterval
    public let isFinal: Bool

    public init(recognizer: LiveRecognizer, words: [LiveWord], end: TimeInterval, isFinal: Bool) {
        (self.recognizer, self.words, self.end, self.isFinal) = (recognizer, words, end, isFinal)
    }
}

/// The engine that writes the live text. The tests use another one than the app.
public protocol LiveTranscriber: Sendable {
    /// The stream ends after `finish`, or throws when the engine fails.
    func start(_ recognizers: [LiveRecognizer]) async throws -> AsyncThrowingStream<LivePiece, Error>
    /// 16 kHz, mono.
    func hear(_ samples: [Float], at: TimeInterval) async
    func finish() async
}
