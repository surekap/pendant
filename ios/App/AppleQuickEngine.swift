import AVFAudio
import Foundation
import PendantKit
import Speech

/// Apple's speech engine for the drafts. It works on this iPhone only.
struct AppleQuickEngine: QuickEngine {
    /// `mul-IN` is one model for English and all Indian languages, also mixed. It writes Latin letters. An iPhone without
    /// it makes drafts only for English.
    static let languages = ["mul-IN", "en-IN"]

    private static func transcriber(_ language: String) -> SpeechTranscriber {
        SpeechTranscriber(locale: Locale(identifier: language), transcriptionOptions: [], reportingOptions: [], attributeOptions: [.audioTimeRange, .transcriptionConfidence])
    }

    func language() async -> QuickLanguage {
        guard SpeechTranscriber.isAvailable else { return .none }
        let offered = Set(await SpeechTranscriber.supportedLocales.map { $0.identifier(.bcp47) })
        guard let language = Self.languages.first(where: offered.contains) else { return .none }
        // Not `AssetInventory.status`: it says "supported" about a model that is there, until this app reserved it.
        let isThere = await SpeechTranscriber.installedLocales.contains { $0.identifier(.bcp47) == language }
        return isThere ? .ready(language) : .needsDownload(language)
    }

    /// This also reserves the language for this app. iOS allows only a few, so the others are given back.
    func download(_ language: String) async throws {
        for old in await AssetInventory.reservedLocales where old.identifier(.bcp47) != language { await AssetInventory.release(reservedLocale: old) }
        try await AssetInventory.assetInstallationRequest(supporting: [Self.transcriber(language)])?.downloadAndInstall()
    }

    func pieces(in file: URL, language: String) async throws -> [LivePiece] {
        let transcriber = Self.transcriber(language), recognizer = LiveRecognizer(locale: language, languages: [language])
        let analyzer = SpeechAnalyzer(modules: [transcriber], options: .init(priority: .utility, modelRetention: .lingering))
        let sound = try AVAudioFile(forReading: file)
        return try await withTaskCancellationHandler {
            async let heard = Self.read(transcriber, recognizer)
            do {
                if let end = try await analyzer.analyzeSequence(from: sound) { try await analyzer.finalizeAndFinish(through: end) } else { await analyzer.cancelAndFinishNow() }
            } catch {
                await analyzer.cancelAndFinishNow() // ends the results too
                throw error
            }
            try Task.checkCancellation()
            return try await heard
        } onCancel: {
            Task { await analyzer.cancelAndFinishNow() }
        }
    }

    private static func read(_ transcriber: SpeechTranscriber, _ recognizer: LiveRecognizer) async throws -> [LivePiece] {
        var pieces: [LivePiece] = []
        for try await result in transcriber.results {
            var words: [LiveWord] = []
            for run in result.text.runs {
                let start = run.audioTimeRange?.start.seconds ?? words.last?.end ?? result.range.start.seconds
                let end = run.audioTimeRange?.end.seconds ?? start
                words.append(LiveWord(text: String(result.text[run.range].characters), start: start, end: end, confidence: run.transcriptionConfidence ?? 0))
            }
            pieces.append(LivePiece(recognizer: recognizer, words: words, end: result.range.end.seconds, isFinal: true))
        }
        return pieces
    }
}
