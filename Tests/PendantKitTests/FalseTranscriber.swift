import Foundation
@testable import PendantKit

/// Writes "w0 w1 …": one word for each second of sound that is not silent. The text is final when `finish` is called.
actor FalseTranscriber: LiveTranscriber {
    struct Broken: Error {}
    private(set) var starts = 0
    private(set) var heard: [(at: TimeInterval, samples: Int)] = []
    private var failsNow = false
    private var failsAlways = false
    private var continuation: AsyncThrowingStream<LivePiece, Error>.Continuation?
    private var recognizer: LiveRecognizer?
    private var words: [LiveWord] = []

    func fail(always: Bool = false) { (failsNow, failsAlways) = (true, always) }

    func start(_ recognizers: [LiveRecognizer]) async throws -> AsyncThrowingStream<LivePiece, Error> {
        starts += 1
        if failsAlways { throw Broken() }
        (recognizer, words) = (recognizers[0], [])
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: LivePiece.self)
        self.continuation = continuation
        return stream
    }

    func hear(_ samples: [Float], at time: TimeInterval) async {
        heard.append((time, samples.count))
        if failsNow {
            failsNow = false
            continuation?.finish(throwing: Broken())
            continuation = nil
            return
        }
        guard let recognizer, samples.contains(where: { abs($0) > 0.01 }) else { return }
        words.append(LiveWord(text: "w\(words.count) ", start: time, end: time + Double(samples.count) / 16_000, confidence: 0.9))
        continuation?.yield(LivePiece(recognizer: recognizer, words: words, end: words[words.count - 1].end, isFinal: false))
    }

    func finish() async {
        if let recognizer, !words.isEmpty { continuation?.yield(LivePiece(recognizer: recognizer, words: words, end: words[words.count - 1].end, isFinal: true)) }
        continuation?.finish()
        continuation = nil
    }
}
