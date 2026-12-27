#if canImport(SoundAnalysis)
import AVFAudio
import SoundAnalysis

/// Apple's sound classifier. It is part of the system: it needs no download and no permission, and works on this device only.
/// It gives speech 0.4 to 0.97, and noise, hum and tones 0.03 or less.
public final class AppleSpeechFinder: SpeechFinder {
    private static let window: TimeInterval = 1, sure = 0.5

    private final class Results: NSObject, SNResultsObserving {
        var speech: TimeInterval = 0, through: TimeInterval = 0
        var problem: (any Error)?

        func request(_ request: SNRequest, didProduce result: SNResult) {
            guard let result = result as? SNClassificationResult, result.classification(forIdentifier: "speech")?.confidence ?? 0 >= AppleSpeechFinder.sure else { return }
            // The windows overlap.
            let start = max(through, result.timeRange.start.seconds), end = result.timeRange.end.seconds
            if end > start { (speech, through) = (speech + end - start, end) }
        }
        func request(_ request: SNRequest, didFailWithError error: any Error) { problem = error }
    }

    private let analyzer: SNAudioStreamAnalyzer, format: AVAudioFormat, results = Results()
    private var place: AVAudioFramePosition = 0

    public init() throws {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: Double(OpusDecoder.sampleRate), channels: 1) else { throw CocoaError(.featureUnsupported) }
        self.format = format
        analyzer = SNAudioStreamAnalyzer(format: format)
        let request = try SNClassifySoundRequest(classifierIdentifier: .version1)
        request.windowDuration = CMTime(seconds: Self.window, preferredTimescale: CMTimeScale(OpusDecoder.sampleRate))
        request.overlapFactor = 0.5
        try analyzer.add(request, withObserver: results)
    }

    public func add(_ samples: [Float]) throws {
        guard !samples.isEmpty else { return }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)), let data = buffer.floatChannelData?[0] else { throw CocoaError(.featureUnsupported) }
        data.update(from: samples, count: samples.count)
        buffer.frameLength = buffer.frameCapacity
        analyzer.analyze(buffer, atAudioFramePosition: place)
        place += AVAudioFramePosition(samples.count)
        if let problem = results.problem { throw problem }
    }

    public func finish() throws -> TimeInterval {
        analyzer.completeAnalysis()
        if let problem = results.problem { throw problem }
        return results.speech
    }
}
#endif
