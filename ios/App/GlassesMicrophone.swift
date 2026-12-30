import AVFAudio
import Foundation
import PendantKit

/// The times of the sound samples. The clock ID is new at each start of the app.
enum GlassesClock {
    private static let id = UUID()

    static var now: SoundTime {
        SoundTime(wall: .now, uptime: Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000_000, clockID: id)
    }

    /// `host`: the clock of the sound system. It is a different one, so only the distance to now is used.
    static func time(ofHost host: UInt64) -> SoundTime {
        now.adding(AVAudioTime.seconds(forHostTime: host) - AVAudioTime.seconds(forHostTime: mach_absolute_time()))
    }
}

/// The microphone of a Bluetooth headset, through Apple's own interfaces only. The glasses are a normal headset for iOS.
@MainActor
final class GlassesMicrophone: MicrophoneInput {
    enum Problem: Error { case notConnected, noFormat }

    var onSound: (@Sendable (SoundBuffer, String?) -> Void)?
    var onEvent: ((MicrophoneEvent) -> Void)?
    var note: (String) -> Void = { _ in }
    private var engine: AVAudioEngine?
    /// Other apps can play at the same time. See `begin`.
    private var shares = true
    private var watching: [any NSObjectProtocol] = []
    /// The headset of this recording.
    private var chosen: String?
    private var meter = InputMeter()
    private var isCallMode: Bool { UserDefaults.standard.bool(forKey: Glasses.callModeKey) }
    private var session: AVAudioSession { .sharedInstance() }

    func headsets() throws -> [Headset] {
        try prepare()
        return ports.map { Headset(id: $0.uid, name: $0.portName) }
    }

    private var ports: [AVAudioSessionPortDescription] { (session.availableInputs ?? []).filter { $0.portType == .bluetoothHFP } }

    /// For a question: this headset when it is connected, or else the microphone of the iPhone. Never another headset.
    func port(for headset: String?) -> String? {
        try? prepare()
        return ports.first { $0.uid == headset }?.uid ?? session.availableInputs?.first { $0.portType == .builtInMic }?.uid
    }

    var input: String? { session.currentRoute.inputs.first?.uid }

    /// iOS lists headsets only in this category.
    private func prepare() throws {
        let options: AVAudioSession.CategoryOptions = shares ? [.allowBluetoothHFP, .mixWithOthers] : [.allowBluetoothHFP]
        let mode: AVAudioSession.Mode = isCallMode ? .voiceChat : .default
        guard session.category != .playAndRecord || session.mode != mode || session.categoryOptions != options else { return }
        try session.setCategory(.playAndRecord, mode: mode, options: options)
    }

    /// With `mixWithOthers`, the sound of another app does not stop the recording. But iOS usually refuses to start such a
    /// recording from the background (`cannotStartRecording`), for example after a call. Then it tries without it.
    func begin(_ id: String?) throws {
        watch()
        do { try start(id) } catch Problem.notConnected { throw Problem.notConnected } catch {
            note("microphone: iOS refused, code \((error as NSError).code) shares=\(shares)")
            guard shares else { throw error }
            shares = false
            do { try start(id) } catch {
                note("microphone: iOS refused, code \((error as NSError).code) shares=false")
                shares = true
                throw error
            }
        }
    }

    private func start(_ id: String?) throws {
        stopEngine()
        try prepare()
        try? session.setPrefersNoInterruptionsFromSystemAlerts(true) // a call that only rings does not stop the sound
        try? session.setAllowHapticsAndSystemSoundsDuringRecording(true)
        try session.setActive(true)
        let port = (session.availableInputs ?? []).first { $0.uid == id }
        if id != nil, port == nil { throw Problem.notConnected }
        try session.setPreferredInput(port)
        if let id { chosen = id }
        let engine = AVAudioEngine(), node = engine.inputNode
        // Apple: the mode alone does not load the sound processing of a call.
        if isCallMode { try node.setVoiceProcessingEnabled(true) }
        let format = node.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw Problem.noFormat }
        // No format here: the route can change at this moment, and a format that does not fit ends the app.
        node.installTap(onBus: 0, bufferSize: AVAudioFrameCount(format.sampleRate / 10), format: nil, block: Self.tap(meter: id == nil ? nil : meter, send: onSound))
        engine.prepare()
        do { try engine.start() } catch {
            node.removeTap(onBus: 0)
            throw error
        }
        self.engine = engine
    }

    /// iOS calls the block on a thread of its own, so it must not belong to the main thread.
    /// `meter`: nil for the engine of a pause. Its sound has no input ID, so nobody can keep it.
    private nonisolated static func tap(meter: InputMeter?, send: (@Sendable (SoundBuffer, String?) -> Void)?) -> AVAudioNodeTapBlock {
        let converter = TapConverter()
        return { buffer, time in
            let session = AVAudioSession.sharedInstance(), port = session.currentRoute.inputs.first
            meter?.add(buffer, from: "port=\(port?.portType.rawValue ?? "none") mode=\(session.mode.rawValue.replacingOccurrences(of: "AVAudioSessionMode", with: ""))")
            let start = time.isHostTimeValid ? GlassesClock.time(ofHost: time.hostTime)
                : GlassesClock.now.adding(-Double(buffer.frameLength) / buffer.format.sampleRate)
            let sound = SoundBuffer(samples: converter.convert(buffer), start: start, inputRate: buffer.format.sampleRate, latency: session.inputLatency)
            send?(sound, meter == nil ? nil : port?.uid)
        }
    }

    private func stopEngine() {
        guard let engine else { return }
        self.engine = nil // its last messages do not count
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        // Apple: an engine that goes away while its own message is handled can hang the app.
        Task {
            try? await Task.sleep(for: .seconds(2))
            withExtendedLifetime(engine) {}
        }
    }

    func end() {
        if !watching.isEmpty { noteSession() }
        stopEngine()
        (meter, chosen) = (InputMeter(), nil)
        watching.forEach(NotificationCenter.default.removeObserver)
        (watching, shares) = ([], true)
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
        try? session.setCategory(.playback, mode: .spokenAudio) // music has its full quality again
    }

    /// For a recording without a voice: what iOS gave, and how it was set.
    private func noteSession() {
        for line in meter.lines() { note("microphone: input \(line)") }
        var system = utsname()
        uname(&system)
        let model = withUnsafeBytes(of: &system.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        let version = ProcessInfo.processInfo.operatingSystemVersion, wide = session.currentRoute.inputs.first?.bluetoothMicrophoneExtension?.highQualityRecording
        func word(_ value: Bool?) -> String { value.map { $0 ? "yes" : "no" } ?? "unknown" }
        note("microphone: session model=\(model) ios=\(version.majorVersion).\(version.minorVersion) call-mode=\(word(isCallMode)) shares=\(word(shares))"
            + " input=\(session.currentRoute.inputs.first?.portType.rawValue ?? "none") muted=\(word(AVAudioApplication.shared.isInputMuted)) gain-percent=\(Int(session.inputGain * 100))"
            + " high-quality-supported=\(word(wide?.isSupported)) high-quality-on=\(word(wide?.isEnabled)) call-processing-in-headset=\(word(session.currentRoute.inputs.first?.hasHardwareVoiceCallProcessing))")
    }

    /// `reason`: the number of iOS. Nil: only the list of the inputs changed.
    nonisolated static func route(reason: UInt?, input: String?, isChosen: Bool, headsets: Int) -> String {
        "microphone: \(reason.map { "route change reason=\($0)" } ?? "inputs changed") input=\(input ?? "none") chosen=\(isChosen ? "yes" : "no") headsets=\(headsets)"
    }

    private func noteRoute(_ reason: UInt?) {
        let port = session.currentRoute.inputs.first
        note(Self.route(reason: reason, input: port?.portType.rawValue, isChosen: port != nil && port?.uid == chosen, headsets: ports.count))
    }

    private func watch() {
        guard watching.isEmpty else { return }
        func add(_ name: Notification.Name, _ event: @escaping @Sendable (Notification) -> MicrophoneEvent?) {
            watching.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] message in
                guard let event = event(message) else { return }
                Task { @MainActor in self?.onEvent?(event) } // after the message, not in it: see `stopEngine`
            })
        }
        add(AVAudioSession.interruptionNotification) { Self.event($0.userInfo) }
        for name in [AVAudioSession.routeChangeNotification, AVAudioSession.availableInputsChangeNotification] {
            watching.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] message in
                let reason = message.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                Task { @MainActor in
                    guard let self, !self.watching.isEmpty else { return }
                    self.noteRoute(reason)
                    self.onEvent?(.inputsChanged)
                }
            })
        }
        // Never watch `inputMuteStateChangeNotification`: Apple turns "press to mute" of a headset on for an app that does, and
        // then a press makes the rest of the recording empty.
        add(AVAudioSession.mediaServicesWereResetNotification) { _ in .engineStopped }
        watching.append(NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: .main) { [weak self] message in
            let changed = (message.object as? AVAudioEngine).map(ObjectIdentifier.init)
            Task { @MainActor in
                guard let self, let engine = self.engine, changed == ObjectIdentifier(engine) else { return }
                self.onEvent?(.engineStopped)
            }
        })
    }

    /// iOS also calls it an interruption when the headset disconnects.
    nonisolated static func event(_ info: [AnyHashable: Any]?) -> MicrophoneEvent? {
        switch (info?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init) {
        case .began:
            let reason = (info?[AVAudioSessionInterruptionReasonKey] as? UInt).flatMap(AVAudioSession.InterruptionReason.init)
            return reason == .routeDisconnected ? .engineStopped : .interrupted
        case .ended: return .interruptionEnded
        default: return nil
        }
    }
}
