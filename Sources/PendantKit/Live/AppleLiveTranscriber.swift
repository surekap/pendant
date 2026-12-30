#if canImport(Speech)
import AVFAudio
import Foundation
import Speech
import Synchronization

/// Apple's speech engine for the live text. It works on this device only. The Mac and the iPhone use the same one.
public actor AppleLiveTranscriber: LiveTranscriber {
    /// The readers of the results use it at the same time as `hear`.
    private final class MapBox: Sendable { let map = Mutex(LiveTimeMap()) }

    private struct Running {
        let analyzer: SpeechAnalyzer
        let input: AsyncStream<AnalyzerInput>.Continuation
        let work: [Task<Void, Never>]
        let map: MapBox
    }

    private static let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
    private var running: Running?

    private let endLimit: Duration

    /// `endLimit`: how long the last text may take. After a long catch-up it needs more time.
    public init(endLimit: Duration = .seconds(10)) { self.endLimit = endLimit }

    private static func module(_ locale: String) -> SpeechTranscriber {
        SpeechTranscriber(locale: Locale(identifier: locale), transcriptionOptions: [], reportingOptions: [.volatileResults, .fastResults],
                          attributeOptions: [.audioTimeRange, .transcriptionConfidence])
    }

    // MARK: - Models

    public static func offered() async -> Set<String> { Set(await SpeechTranscriber.supportedLocales.map { $0.identifier(.bcp47) }) }

    /// Not `AssetInventory.status`: it says "supported" about a model that is there, until this app reserved it.
    public static func isInstalled(_ recognizer: LiveRecognizer) async -> Bool {
        await SpeechTranscriber.installedLocales.contains { $0.identifier(.bcp47) == recognizer.locale }
    }

    /// Only after a click of the user. The download reserves the language for this app, and the system allows only a few: the
    /// ones that `plan` does not need are given back.
    public static func download(_ recognizer: LiveRecognizer, plan: Set<String>) async throws {
        for old in await AssetInventory.reservedLocales where !plan.contains(old.identifier(.bcp47)) { await AssetInventory.release(reservedLocale: old) }
        try await AssetInventory.assetInstallationRequest(supporting: [module(recognizer.locale)])?.downloadAndInstall()
    }

    // MARK: - The session

    public func start(_ recognizers: [LiveRecognizer]) async throws -> AsyncThrowingStream<LivePiece, Error> {
        await cancel()
        let modules = recognizers.map { Self.module($0.locale) }
        let analyzer = SpeechAnalyzer(modules: modules)
        try await analyzer.prepareToAnalyze(in: Self.format)
        let (sound, input) = AsyncStream.makeStream(of: AnalyzerInput.self)
        let (pieces, output) = AsyncThrowingStream.makeStream(of: LivePiece.self)
        try await analyzer.start(inputSequence: sound)
        let map = MapBox()
        let readers = zip(recognizers, modules).map { recognizer, module in
            Task {
                do {
                    for try await result in module.results { output.yield(Self.piece(result, recognizer, map)) }
                } catch { output.finish(throwing: error) }
            }
        }
        let end = Task {
            for reader in readers { await reader.value }
            output.finish()
        }
        running = Running(analyzer: analyzer, input: input, work: readers + [end], map: map)
        return pieces
    }

    private static func piece(_ result: SpeechTranscriber.Result, _ recognizer: LiveRecognizer, _ box: MapBox) -> LivePiece {
        let map = box.map.withLock { $0 }
        var words: [LiveWord] = []
        for run in result.text.runs {
            let text = String(result.text[run.range].characters)
            let time = run.audioTimeRange.map { map.range($0.start.seconds, $0.end.seconds) }
            let start = time?.lowerBound ?? words.last?.end ?? map.range(result.range.start.seconds, result.range.end.seconds).lowerBound
            words.append(LiveWord(text: text, start: start, end: time?.upperBound ?? start, confidence: run.transcriptionConfidence ?? 0))
        }
        return LivePiece(recognizer: recognizer, words: words, end: map.range(result.range.end.seconds, result.range.end.seconds).upperBound, isFinal: result.isFinal)
    }

    public func hear(_ samples: [Float], at time: TimeInterval) async {
        guard let running, !samples.isEmpty, let buffer = AVAudioPCMBuffer(pcmFormat: Self.format, frameCapacity: AVAudioFrameCount(samples.count)),
              let sound = buffer.int16ChannelData?[0] else { return }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        for (index, sample) in samples.enumerated() { sound[index] = Int16(max(-1, min(1, sample)) * 32_767) }
        running.map.map.withLock { $0.add(samples: samples.count, at: time) }
        running.input.yield(AnalyzerInput(buffer: buffer))
    }

    /// Waits for the last text, but not for ever: the next session waits too.
    public func finish() async {
        guard let ending = running else { return }
        running = nil
        ending.input.finish()
        let limit = Task {
            try await Task.sleep(for: endLimit)
            await ending.analyzer.cancelAndFinishNow()
        }
        try? await ending.analyzer.finalizeAndFinishThroughEndOfInput()
        for work in ending.work { await work.value }
        limit.cancel()
    }

    private func cancel() async {
        guard let old = running else { return }
        running = nil
        old.input.finish()
        old.work.forEach { $0.cancel() }
        await old.analyzer.cancelAndFinishNow()
    }
}
#endif
