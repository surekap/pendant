import Foundation

public struct Headset: Codable, Equatable, Sendable, Identifiable {
    /// The ID that iOS gives it.
    public let id: String
    public let name: String
    public init(id: String, name: String) { (self.id, self.name) = (id, name) }
}

public enum MicrophoneEvent: Sendable {
    /// A headset came or went, or iOS selected another input.
    case inputsChanged
    /// A call or another app took the microphone.
    case interrupted
    case interruptionEnded
    /// iOS stopped the engine, for example after a change of the sample rate.
    case engineStopped
}

/// The microphone of iOS. The tests give a false one.
@MainActor
public protocol MicrophoneInput: AnyObject {
    /// Comes on any thread, with the ID of the input that iOS uses at that moment.
    var onSound: (@Sendable (SoundBuffer, String?) -> Void)? { get set }
    var onEvent: ((MicrophoneEvent) -> Void)? { get set }
    /// The headsets with a microphone that are connected now.
    func headsets() throws -> [Headset]
    /// Turns the microphone on. Nil: with any input. A second call begins again.
    func begin(_ id: String?) throws
    /// The input that iOS uses now.
    var input: String? { get }
    func end()
}

/// Records with one headset, and only with that one. The app calls `tick` a few times each second; the time comes from
/// outside. It has no access to the pages of the Pendant.
@MainActor
public final class MicrophoneRecorder {
    public enum Pause: String, Equatable, Sendable { case notConnected, interrupted, needsTheApp }
    public enum State: Equatable, Sendable { case off, starting, recording, paused(Pause) }
    public enum Ended: String, Equatable, Sendable { case person, noHeadset, notTheHeadset, refused, pauseTooLong, noSpace, cannotSave }

    static let settle: TimeInterval = 5, longestPause: TimeInterval = 600, lookAgain: TimeInterval = 5
    /// How long nothing can be heard before the screen says so: from the beginning, and after the first sound. A headset can
    /// send zeros while nobody speaks.
    static let silenceAtFirst: TimeInterval = 5, silence: TimeInterval = 15
    /// After this, the first sound does not count any more: the microphone can be dead.
    static let longSilence: TimeInterval = 60
    public nonisolated static let leastSpace: Int64 = 1_000_000_000

    public private(set) var state = State.off { didSet { if state != oldValue { note("microphone: \(Self.name(state))"); changed() } } }
    public private(set) var recording: UUID?
    /// Sound of this recording.
    public private(set) var seconds: TimeInterval = 0
    /// 0 to 1.
    public private(set) var level: Float = 0
    public private(set) var isSilent = false
    /// Something could be heard since the headset came, and not too long ago.
    public private(set) var wasHeard = false
    public private(set) var lastEnd: Ended?
    public var changed: () -> Void = {}
    /// After an end, when all of it is on the disk.
    public var closed: () -> Void = {}
    /// For the log. Never with the name of a headset.
    public var note: (String) -> Void = { _ in }
    /// Each piece of sound after the writer took it, for the live text. It comes on the queue of the disk work, so it must be
    /// quick. It counts from the next start.
    public var copy: (@Sendable (SoundBuffer) -> Void)?

    private let input: MicrophoneInput
    private let store: SoundPartStore
    private let freeSpace: @Sendable () -> Int64?
    private let clock: @Sendable () -> SoundTime
    private var headset = ""
    private var gate: SoundGate?
    /// When the present state began to wait for the route, or the gate opened.
    private var since: SoundTime
    /// The first moment without the headset. Tries that fail do not change it.
    private var pausedSince: SoundTime?
    private var lastTry: SoundTime
    private var lastSpace: SoundTime
    private var closing: Task<Void, Never>?
    /// During the start: the gate is open, and the first sound did not come yet.
    private var waitsForSound = false
    /// The engine that only keeps the app alive in a pause is on.
    private var idles = false

    public init(input: MicrophoneInput, store: SoundPartStore, freeSpace: @escaping @Sendable () -> Int64?, clock: @escaping @Sendable () -> SoundTime) {
        (self.input, self.store, self.freeSpace, self.clock) = (input, store, freeSpace, clock)
        since = clock()
        (lastTry, lastSpace) = (since, since)
        input.onEvent = { [weak self] in self?.take($0) }
    }

    public var isOn: Bool { state != .off }

    public func start(_ headset: String) {
        guard state == .off else { return }
        (self.headset, lastEnd, seconds, level, isSilent, wasHeard, pausedSince) = (headset, nil, 0, 0, false, false, nil)
        if let free = freeSpace(), free < Self.leastSpace { return fail(.noSpace) }
        guard isConnected else { return fail(.noHeadset) }
        let id = UUID(), store = store
        guard let writer = try? SoundPartWriter(recording: id, save: { try store.save($0) }) else { return fail(.cannotSave) }
        let gate = SoundGate(writer: writer, headset: headset, copy: copy)
        input.onSound = { [weak gate] in gate?.take($0, from: $1) }
        do { try input.begin(headset) } catch { return fail(.refused) }
        (self.gate, recording, since, waitsForSound, idles, state) = (gate, id, clock(), false, false, .starting)
    }

    /// Returns when the sound is on the disk.
    public func stop() async {
        finish(.person)
        await saved()
    }

    /// Waits for the work on the disk.
    func saved() async {
        await closing?.value
        await gate?.settled()
    }

    /// The person opened the app: iOS now permits what it refused in the background.
    public func appOpened() {
        guard case .paused(let pause) = state, !endsAfterLongPause(), pause != .notConnected else { return }
        goOn()
    }

    public func tick() {
        let now = clock()
        switch state {
        case .off: return
        case .starting:
            if waitsForSound, input.input == headset, let facts = gate?.facts, facts.hasSound, !facts.wasWrongInput {
                (since, pausedSince, waitsForSound, state) = (now, nil, false, .recording)
                watch(now)
            } else if now.seconds(since: since) >= Self.settle {
                if pausedSince == nil { finish(.notTheHeadset) } else { pause(.notConnected) }
            } else if input.input != headset {
                waitsForSound = false
            } else if !waitsForSound || gate?.facts.wasWrongInput == true {
                // The route is right. It is a recording only when sound comes.
                gate?.open(at: now)
                waitsForSound = true
            }
        case .recording: watch(now)
        case .paused(let pause):
            guard !endsAfterLongPause(), pause != .interrupted, now.seconds(since: lastTry) >= Self.lookAgain else { return }
            goOn()
        }
        changed()
    }

    private func watch(_ now: SoundTime) {
        guard let facts = gate?.facts else { return }
        (seconds, level, wasHeard, isSilent) = (facts.seconds, facts.level, facts.wasHeard && facts.silent < Self.longSilence, facts.silent >= (facts.wasHeard ? Self.silence : Self.silenceAtFirst))
        if facts.hasFailed { return finish(.cannotSave) }
        if input.input != headset || facts.wasWrongInput { return pause(.notConnected) }
        if let last = facts.last, max(0, now.seconds(since: last)) >= Self.lookAgain, now.seconds(since: since) >= Self.lookAgain { return again() }
        if now.seconds(since: lastSpace) >= Self.lookAgain {
            lastSpace = now
            if let free = freeSpace(), free < Self.leastSpace { finish(.noSpace) }
        }
    }

    private func take(_ event: MicrophoneEvent) {
        if event == .engineStopped || event == .interrupted { idles = false }
        switch (event, state) {
        case (_, .off): return
        case (.interrupted, _): pause(.interrupted)
        case (.interruptionEnded, .paused(.interrupted)): if !endsAfterLongPause() { goOn() }
        case (.inputsChanged, .recording): if input.input != headset { pause(.notConnected) }
        case (.inputsChanged, .paused(.notConnected)): if !endsAfterLongPause(), isConnected { goOn() }
        case (.engineStopped, .recording): again()
        // The rate changes while the route settles. When iOS refuses, `tick` ends the start.
        case (.engineStopped, .starting): try? input.begin(headset)
        default: break // `tick` looks later
        }
    }

    private var isConnected: Bool { (try? input.headsets())?.contains { $0.id == headset } ?? false }

    /// The engine stopped, or gives no sound.
    private func again() {
        gate?.pause(.lost)
        pausedSince = pausedSince ?? clock()
        goOn()
    }

    private func goOn() {
        lastTry = clock()
        guard isConnected else { return pause(.notConnected) }
        idles = false
        do {
            try input.begin(headset)
            (since, waitsForSound, state) = (clock(), false, .starting)
        } catch {
            state = .paused(.needsTheApp)
        }
    }

    private func pause(_ reason: Pause) {
        let now = clock()
        gate?.pause(reason == .interrupted ? .interrupted : .notConnected)
        (pausedSince, lastTry, level) = (pausedSince ?? now, now, 0)
        // iOS lets the app run in the background only while the microphone is on. The gate is shut, so nothing of this sound
        // is kept. Without it, the recording could not go on when the headset returns.
        // It is started only when it is off: iOS can refuse each start in the background.
        if reason == .notConnected, !idles {
            do {
                try input.begin(nil)
                idles = true
            } catch {
                state = .paused(.needsTheApp)
                return
            }
        }
        state = .paused(reason)
    }

    private func endsAfterLongPause() -> Bool {
        guard let pausedSince, clock().seconds(since: pausedSince) >= Self.longestPause else { return false }
        finish(.pauseTooLong)
        return true
    }

    private func fail(_ reason: Ended) {
        input.onSound = nil
        input.end()
        lastEnd = reason
        note("microphone: no start, \(reason.rawValue)")
        changed()
    }

    private func finish(_ reason: Ended) {
        guard state != .off else { return }
        let isStillTheHeadset = state == .recording && input.input == headset
        input.onSound = nil
        let gate = gate, time = clock(), before = closing
        input.end()
        note("microphone: end \(reason.rawValue)")
        (lastEnd, self.gate, recording, level, isSilent) = (reason, nil, nil, 0, false)
        closing = Task { [weak self] in
            await before?.value
            if let heard = await gate?.end(reason.asEnd, at: time, keepsLast: isStillTheHeadset), heard.seconds > 0 { self?.note("microphone: recorded \(heard.numbers)") }
            self?.closed()
        }
        state = .off
    }

    private static func name(_ state: State) -> String {
        switch state {
        case .off: "off"
        case .starting: "starting"
        case .recording: "recording"
        case .paused(let reason): "paused \(reason.rawValue)"
        }
    }
}

private extension MicrophoneRecorder.Ended {
    var asEnd: SoundPart.End {
        switch self {
        case .pauseTooLong: .pauseTooLong
        case .noSpace: .noSpace
        case .cannotSave: .failed
        case .person, .noHeadset, .notTheHeadset, .refused: .person
        }
    }
}

/// Lets sound through to the writer only when it surely came from the headset: iOS used the headset when the buffer came, and
/// also when the next one came. The disk work is on a queue of its own.
final class SoundGate: @unchecked Sendable {
    struct Facts {
        var seconds: TimeInterval = 0, silent: TimeInterval = 0, level: Float = 0
        /// The last buffer from the headset. After the opening, the time of the opening.
        var last: SoundTime?
        var wasWrongInput = false, hasFailed = false
        /// Something came from the headset after the opening.
        var hasSound = false
        /// Somebody could hear something in this recording.
        var wasHeard = false
    }

    private let queue = DispatchQueue(label: "Microphone.parts", qos: .userInitiated)
    private let headset: String
    private let copy: (@Sendable (SoundBuffer) -> Void)?
    // Only on the queue.
    private let writer: SoundPartWriter
    private var isOpen = false
    private var held: SoundBuffer?
    private var meter = SoundMeter()
    // With the lock, so that the screen never waits for the disk.
    private let lock = NSLock()
    private var current = Facts()
    var facts: Facts { lock.withLock { current } }

    init(writer: SoundPartWriter, headset: String, copy: (@Sendable (SoundBuffer) -> Void)? = nil) { (self.writer, self.headset, self.copy) = (writer, headset, copy) }

    func open(at time: SoundTime) {
        lock.withLock { (current.last, current.wasWrongInput, current.silent, current.hasSound, current.wasHeard) = (time, false, 0, false, false) }
        queue.async { [self] in (isOpen, held) = (true, nil) }
    }

    func take(_ buffer: SoundBuffer, from input: String?) {
        queue.async { [self] in
            guard isOpen else { return }
            guard input == headset else {
                (isOpen, held) = (false, nil)
                return lock.withLock { current.wasWrongInput = true }
            }
            let ready = held
            held = buffer
            let loud = SoundMeter.decibels(power: SoundMeter.power(buffer.samples)), isSilent = SoundMeter.isSilent(buffer.samples)
            lock.withLock {
                (current.last, current.hasSound) = (buffer.start.adding(buffer.seconds), true)
                current.seconds += buffer.seconds
                current.silent = isSilent ? current.silent + buffer.seconds : 0
                if !isSilent { current.wasHeard = true }
                current.level = isSilent ? 0 : Float(min(1, max(0, 1 + loud / 50))) // 50 dB
            }
            if let ready { save(ready) }
        }
    }

    func pause(_ reason: SoundPart.Gap) {
        queue.async { [self] in
            (isOpen, held) = (false, nil)
            write { try writer.pause(reason) }
        }
    }

    /// The levels of what was saved.
    func end(_ reason: SoundPart.End, at time: SoundTime, keepsLast: Bool) async -> SoundMeter {
        await withCheckedContinuation { done in
            queue.async { [self] in
                if isOpen, keepsLast, let held { save(held) }
                (isOpen, held) = (false, nil)
                write { try writer.end(reason, at: time) }
                done.resume(returning: meter)
            }
        }
    }

    func settled() async { await withCheckedContinuation { done in queue.async { done.resume() } } }

    private func save(_ buffer: SoundBuffer) {
        meter.add(buffer.samples)
        write { try writer.add(buffer) }
        copy?(buffer)
    }

    private func write(_ work: () throws -> Void) {
        do { try work() } catch { lock.withLock { current.hasFailed = true } }
    }
}
