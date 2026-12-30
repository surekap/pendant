import AVFoundation
import Foundation
import NaturalLanguage
import PendantKit

/// Hears a question. The app has one, and the tests and the simulator have others.
@MainActor
protocol AssistantEar: AnyObject {
    /// First an empty text, when sound of the right microphone comes. Then all words until now, each time they change. The stream ends after `stop`, when the engine gave its last words. It throws
    /// `interrupted` when a call or another app took the microphone.
    func hear(headset: String?) async throws -> AsyncThrowingStream<String, any Error>
    /// The words came through a headset, such as the glasses, and not through the iPhone.
    var isHeadset: Bool { get }
    /// The microphone is off when this returns.
    func stop()
}

/// Speaks an answer.
@MainActor
protocol AssistantMouth: AnyObject {
    /// All sentences are spoken, or it was stopped.
    var ended: () -> Void { get set }
    var isSpeaking: Bool { get }
    /// The person's choice for each language.
    var voices: [String: String] { get set }
    /// `voice`: nil for the one of the language.
    func say(_ sentence: String, voice: String?) throws
    /// No more sentences come.
    func finish()
    /// `leavesSound`: something else plays already, so the audio session stays as it is.
    func stop(leavesSound: Bool)
}

extension AssistantMouth {
    func stop() { stop(leavesSound: false) }
    func say(_ sentence: String) throws { try say(sentence, voice: nil) }
}

enum AssistantEarProblem: Error { case noLanguage, noMicrophone, interrupted }

/// The microphone of the glasses or of the iPhone, and Apple's speech engine on this iPhone. Nothing of the sound is kept.
@MainActor
final class RealEar: AssistantEar {
    /// Its own one: each has only one listener, and the other one belongs to the personal notes.
    private let microphone = GlassesMicrophone()
    private let transcriber = AppleLiveTranscriber(endLimit: .seconds(2))
    /// Waits until no draft uses the engine, and gives the language.
    private let language: () async -> String?
    private var sound: AsyncStream<[Float]>.Continuation?
    /// `end()` of the microphone changes the audio session, so it comes one time only: a personal note can have begun meanwhile.
    private var isOpen = false
    private var tries = 0
    private var wasInterrupted = false
    private(set) var isHeadset = false

    init(note: @escaping (String) -> Void, language: @escaping () async -> String?) {
        self.language = language
        microphone.note = note
    }

    func hear(headset: String?) async throws -> AsyncThrowingStream<String, any Error> {
        stop()
        tries += 1
        let this = tries
        guard let name = await language() else { throw AssistantEarProblem.noLanguage }
        let pieces = try await transcriber.start([LiveRecognizer(locale: name, languages: ["en"])])
        guard this == tries, !Task.isCancelled else {
            await transcriber.finish()
            throw CancellationError()
        }
        let (samples, input) = AsyncStream.makeStream(of: [Float].self)
        do {
            guard let port = microphone.port(for: headset) else { throw AssistantEarProblem.noMicrophone }
            isHeadset = port == headset
            microphone.onSound = { buffer, from in if from == port { input.yield(buffer.samples) } }
            var restarts = 0
            microphone.onEvent = { [weak self] event in
                guard let self, isOpen else { return }
                switch event {
                case .inputsChanged, .interruptionEnded: return
                case .engineStopped where restarts < 3:
                    // Usual at the start with a headset: the sample rate changes.
                    restarts += 1
                    if (try? microphone.begin(port)) != nil { return }
                case .engineStopped, .interrupted: break
                }
                wasInterrupted = true
                stop()
            }
            (isOpen, wasInterrupted) = (true, false)
            sound = input
            try microphone.begin(port)
        } catch {
            stop()
            await transcriber.finish()
            throw error
        }
        let transcriber = transcriber
        let (words, output) = AsyncThrowingStream.makeStream(of: String.self)
        Task {
            var heard = 0
            for await some in samples {
                if heard == 0 { output.yield("") }
                await transcriber.hear(some, at: Double(heard) / 16_000)
                heard += some.count
            }
            await transcriber.finish()
        }
        let work = Task { @MainActor [weak self] in
            var question = AssistantQuestion()
            do {
                for try await piece in pieces {
                    question.take(piece)
                    output.yield(question.text)
                }
                output.finish(throwing: self?.wasInterrupted == true ? AssistantEarProblem.interrupted : nil)
            } catch { output.finish(throwing: error) }
        }
        output.onTermination = { _ in work.cancel() }
        return words
    }

    func stop() {
        tries += 1
        guard isOpen else { return }
        isOpen = false
        microphone.end()
        sound?.finish()
        sound = nil
    }
}

/// Apple's own voice.
@MainActor
final class RealMouth: NSObject, AssistantMouth, AVSpeechSynthesizerDelegate {
    var ended: () -> Void = {}
    private(set) var isSpeaking = false
    private let voice = AVSpeechSynthesizer()
    private var waiting = 0
    private var isComplete = false
    var voices: [String: String] = [:]
    /// The list of iOS takes a moment, so it is read one time for each answer.
    private var installed: [AssistantVoices.Voice] = []

    override init() {
        super.init()
        voice.delegate = self
        // A call stops the voice, and the voice does not always say so.
        NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] message in
            guard GlassesMicrophone.event(message.userInfo) == .interrupted else { return }
            Task { @MainActor in self?.stop() }
        }
    }

    func say(_ sentence: String, voice id: String?) throws {
        if !isSpeaking {
            installed = AssistantVoices.installed()
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
            try AVAudioSession.sharedInstance().setActive(true)
            (isSpeaking, isComplete) = (true, false)
        }
        let words = AVSpeechUtterance(string: sentence)
        words.voice = id.flatMap(AVSpeechSynthesisVoice.init(identifier:)) ?? voice(for: sentence)
        waiting += 1
        voice.speak(words)
    }

    /// Nil: the one of the iPhone. A short sentence does not tell its language.
    private func voice(for sentence: String) -> AVSpeechSynthesisVoice? {
        let own = String(AVSpeechSynthesisVoice.currentLanguageCode().prefix { $0 != "-" })
        let language = sentence.count > 20 ? NLLanguageRecognizer.dominantLanguage(for: sentence)?.rawValue ?? own : own
        if let one = AssistantVoices.pick(language, of: installed, chosen: voices[language], regions: Locale.preferredLanguages), let voice = AVSpeechSynthesisVoice(identifier: one.id) { return voice }
        return language == own ? nil : AVSpeechSynthesisVoice(language: language)
    }

    func finish() {
        isComplete = true
        if isSpeaking, waiting == 0 { end() }
    }

    func stop(leavesSound: Bool) {
        guard isSpeaking else { return }
        waiting = 0
        voice.stopSpeaking(at: .immediate)
        end(leavesSound: leavesSound)
    }

    private func end(leavesSound: Bool = false) {
        isSpeaking = false
        if !leavesSound { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
        ended()
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in
            guard isSpeaking, waiting > 0 else { return }
            waiting -= 1
            if waiting == 0, isComplete { end() }
        }
    }
}
