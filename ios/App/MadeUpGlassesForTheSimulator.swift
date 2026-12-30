#if targetEnvironment(simulator)
import Foundation
import PendantKit

/// The simulator has no Bluetooth headset. Start the app with `-madeUpGlasses list|ready|choices|recording|silent|paused` to
/// see the screens (`ready`: they are chosen, for the live text), and with `-madeUpScreen clip -madeUpDraft ready|download|none -Phone.quickTexts '<true/>'` to see one recording. The
/// sound is a tone, made here.
@MainActor
final class MadeUpGlasses: MicrophoneInput {
    static let what = UserDefaults.standard.string(forKey: "madeUpGlasses")

    var onSound: (@Sendable (SoundBuffer, String?) -> Void)?
    var onEvent: ((MicrophoneEvent) -> Void)?
    var input: String?
    private var connected = [Headset(id: "1", name: "Ray-Ban | Meta"), Headset(id: "2", name: "Car")]
    private var playing: Task<Void, Never>?

    func headsets() throws -> [Headset] { connected }
    func end() { (input, playing) = (nil, nil) }

    func begin(_ id: String?) throws {
        input = id ?? "iPhone"
        playing?.cancel()
        playing = Task { [weak self] in
            while !Task.isCancelled, let self, let input = self.input {
                let loud = Self.what == "silent" ? 0 : Float.random(in: 0.02...0.5)
                self.onSound?(SoundBuffer(samples: (0..<1_600).map { loud * sin(Float($0) / 6) }, start: GlassesClock.now.adding(-0.1), inputRate: 16_000, latency: 0.1), input)
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    static func make() -> Glasses {
        let microphone = MadeUpGlasses(), folder = FileManager.default.temporaryDirectory.appendingPathComponent("made-up-glasses", isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        for (ago, loud) in [(7_200.0, Float(0.2)), (90_000, 0.002), (91_000, 0)] {
            guard let writer = try? SoundPartWriter(recording: UUID(), save: { try SoundPartStore(folder: folder).save($0) }) else { continue }
            let start = GlassesClock.now.adding(-ago)
            for place in 0..<75 { try? writer.add(SoundBuffer(samples: (0..<16_000).map { loud * sin(Float($0) / 6) }, start: start.adding(Double(place)), inputRate: 16_000, latency: 0.1)) }
            try? writer.end(.person, at: start.adding(75))
        }
        let settings = UserDefaults(suiteName: "madeUpGlasses")!
        settings.removePersistentDomain(forName: "madeUpGlasses")
        if what == "ready" { settings.set(try? JSONEncoder().encode(microphone.connected[0]), forKey: Glasses.headsetKey) }
        let glasses = Glasses(microphone: microphone, folder: folder, settings: settings, askPermission: { true }, notify: { _ in })
        Task {
            try? await Task.sleep(for: .seconds(2))
            guard what != "list", what != "ready" else { return }
            await glasses.press()
            guard what != "choices" else { return }
            glasses.choose(microphone.connected[0])
            try? await Task.sleep(for: .seconds(4))
            guard what == "paused" else { return }
            microphone.connected = []
            microphone.input = "iPhone"
            microphone.onEvent?(.inputsChanged)
        }
        return glasses
    }
}
#endif
