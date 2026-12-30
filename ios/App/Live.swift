import Domain
import Foundation
import PendantKit

/// Live text of one device, made and shown on this iPhone. Of the Pendant it gets a copy of each page after the page was
/// stored, and of a microphone a copy of the sound that the recorder took. It cannot reach the uploads or the freeing, and
/// nothing here confirms a page. What is different between the devices is in `LiveDevice`.
///
/// The engine runs only while the app is on the screen. In the background, iOS wakes the app for a short time for each
/// page, and that time belongs to the safe copy. The sound of that time waits here, and gets its text when the app opens.
@MainActor
final class Live: ObservableObject {
    /// So much sound waits while the app is away. The draft of the recording has the rest.
    static let mostWaiting: TimeInterval = 10 * 60
    /// iOS can end the app at any time.
    static let saveEvery: TimeInterval = 10
    /// Without new sound, the screen may go dark after this time.
    static let screenStaysOn: TimeInterval = 5 * 60
    private static let deviceKey = "Live.device"

    struct Choice: Equatable, Identifiable { let id, name: String }

    /// The devices that the person can choose now.
    @Published private(set) var there: [Choice] = []
    /// The device of the session, and before it the one that "Go live" takes.
    @Published private(set) var chosen: String?
    @Published private(set) var says = LiveSays()
    /// Why the sound of the device did not come, or ended.
    @Published private(set) var problem: String?
    @Published private(set) var state = LiveWatch.State.waiting
    @Published private(set) var engine = LiveScribe.Engine.idle
    @Published private(set) var isOn = false
    /// After Stop, until the engine wrote its last words.
    @Published private(set) var isEnding = false
    @Published private(set) var lines: [LiveLine] = []
    /// The last words can still change.
    @Published private(set) var changing: [LiveLine] = []
    /// "Go live" opens the page.
    @Published var asksPage = false

    var note: (String) -> Void = { _ in }
    /// Live text begins or ends: the drafts must wait, or can go on.
    var turned: () -> Void = {}
    var devices: [LiveDevice] = [] { didSet { look() } }
    var keepScreenOn: (Bool) -> Void = { _ in }
    var isPageVisible = false { didSet { updateScreen(.now) } }
    var isBusy: Bool { isOn || isEnding }

    private enum Work { case event(LiveEvent), newEngine, pause(ExtraTime) }

    private let scribe: LiveScribe
    private let queue: AsyncStream<Work>.Continuation
    private let system: ExtraTime.System
    private let settings: UserDefaults
    /// Of this session or the last one.
    private var device: LiveDevice?
    /// The person chose another device: it begins after the last words of this one.
    private var changesDevice = false
    /// The device ended while the app was away. The session ends at the return, after the sound that waits got its text.
    private var endsAtReturn = false
    private var worker: Task<Void, Never>?
    private var ticking: Task<Void, Never>?
    private var session = UUID()
    private var source = PendantStreamSource()
    private var microphone = MicrophoneStreamSource()
    private var watch = LiveWatch(start: .now)
    private var track = LiveTrack()
    private var waiting: [LiveChunk] = []
    private var pages: (first: PendantPageIdentity, last: PendantPageIdentity)?
    /// The clock of the sound that the engine got.
    private var heard: DateInterval?
    private var lastSound = Date.distantPast
    private var saved: (lines: [LiveLine], at: Date)?
    /// By the device: two devices can have the same time.
    private var deleted: [(device: String, span: DateInterval)] = []
    private var isActive = true

    /// `plan` waits until no draft uses the engine, and gives the language whose file is on this iPhone.
    init(transcriber: any LiveTranscriber, system: ExtraTime.System = .iOS, settings: UserDefaults = .standard, plan: @escaping () async -> [LiveRecognizer]) {
        (self.system, self.settings) = (system, settings)
        scribe = LiveScribe(store: nil, transcriber: transcriber, plan: plan)
        let (works, queue) = AsyncStream.makeStream(of: Work.self)
        self.queue = queue
        scribe.onChange = { [weak self] in self?.showText() }
        worker = Task { [weak self] in for await work in works { await self?.run(work) } }
    }

    deinit { queue.finish() }

    // MARK: The device

    /// Which devices are there now. The last choice is kept while its device is away.
    func look() {
        let new = devices.filter { $0.isThere() }.map { Choice(id: $0.id, name: $0.name) }
        if new != there { there = new }
        guard !isBusy else { return }
        let last = settings.string(forKey: Self.deviceKey), id = new.first { $0.id == last }?.id ?? new.first?.id
        if id != chosen { chosen = id }
    }

    /// During a session, the sound of the other device begins after the last words of this one. They are never mixed.
    func choose(_ id: String, now: Date = .now) {
        guard there.contains(where: { $0.id == id }), id != chosen else { return }
        settings.set(id, forKey: Self.deviceKey)
        chosen = id
        if isOn {
            changesDevice = true
            stop(now: now)
        }
    }

    /// The device gives no sound any more, for example because the person ended its recording.
    func ended(_ id: String, problem: String?, now: Date = .now) {
        guard isOn, device?.id == id else { return }
        self.problem = problem
        if isActive { stop(now: now, byPerson: false) } else { endsAtReturn = true }
    }

    // MARK: The person

    /// It needs no Mac, no network, and no connection at this moment: the page says what is missing.

    func start(now: Date = .now, opensPage: Bool = true) {
        if opensPage { asksPage = true }
        guard !isBusy else { return }
        look()
        guard let device = devices.first(where: { $0.id == chosen }) else { return }
        (self.device, problem, endsAtReturn) = (device, nil, false)
        (session, source, microphone, watch, track) = (UUID(), PendantStreamSource(since: now), MicrophoneStreamSource(), LiveWatch(start: now), LiveTrack())
        (waiting, pages, heard, saved, lastSound) = ([], nil, nil, nil, now)
        (lines, changing, isOn) = ([], [], true)
        turned()
        note("live: start")
        note("live: device=\(device.id)")
        queue.yield(.event(.began(session, now)))
        show(now, isNew: true)
        ticking = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled else { return }
                tick()
            }
        }
        Task { [session] in
            let wrong = await device.begin()
            guard isOn, session == self.session else { return device.end(true) } // the person was faster
            if let wrong { ended(device.id, problem: wrong) }
        }
    }

    /// Ends the live text. What the recording of the device does then is the matter of the device.
    func stop(now: Date = .now, byPerson: Bool = true) {
        guard isOn else { return }
        if let rest = microphone.rest() { take(.chunk(rest), page: nil, now: now) }
        if isActive { hear(now, waits: false) }
        (isOn, isEnding, waiting) = (false, true, [])
        (ticking, _) = (nil, ticking?.cancel())
        updateScreen(now)
        queue.yield(.event(.ended(session, now)))
        device?.end(byPerson)
    }

    /// After the engine failed, or after the language file came.
    func newEngine() { if isOn { queue.yield(.newEngine) } }

    /// The person deleted the recording with this sound.
    func remove(_ span: DateInterval, of device: String) {
        deleted.append((device, span))
        (lines, changing) = (left(lines), left(changing))
    }

    // MARK: The app

    func take(_ page: PendantPageIngestion, now: Date = .now) {
        guard isOn, device?.id == LiveDevice.pendantID else { return }
        let identity = switch page.result { case .stored(let record), .duplicate(let record): record.identity }
        take(source.take(page, now: now), of: identity, now: now)
    }

    func take(_ result: PendantStreamSource.Result, of page: PendantPageIdentity, now: Date) {
        guard isOn, device?.id == LiveDevice.pendantID else { return }
        take(result, page: page, now: now)
    }

    /// Sound of a microphone that the recorder of this device took.
    func take(_ sound: SoundBuffer, from id: String, now: Date = .now) {
        guard isOn, device?.id == id else { return }
        for chunk in microphone.take(sound) { take(.chunk(chunk), page: nil, now: now) }
    }

    private func take(_ result: PendantStreamSource.Result, page: PendantPageIdentity?, now: Date) {
        // After a new connection, the Pendant sends its pages again, and the source forgets old ones.
        if case .chunk(let chunk) = result, !track.isNew(chunk) || waiting.contains(where: { $0.number == chunk.number }) {
            watch.take(.older(seconds: Int(now.timeIntervalSince(chunk.end))), now: now)
            return show(now)
        }
        watch.take(result, now: now)
        if case .chunk(let chunk) = result {
            if let page { pages = (pages?.first ?? page, page) }
            if device?.says(.live).isLive == true { lastSound = now } // a microphone also gives silence
            waiting.append(chunk)
            waiting.sort { $0.number < $1.number }
            while waiting.reduce(0, { $0 + $1.duration }) > Self.mostWaiting { waiting.removeFirst() }
        }
        if isActive { hear(now, waits: true) }
        show(now)
    }

    func activeChanged(_ isActive: Bool, now: Date = .now) {
        guard isActive != self.isActive else { return }
        self.isActive = isActive
        guard isBusy else { return }
        if isActive {
            if isOn { hear(now, waits: false) } // the sound that was dropped does not come any more
            if endsAtReturn { return stop(now: now, byPerson: false) }
            tick(now)
        } else {
            queue.yield(.pause(ExtraTime("live text", system: system)))
        }
    }

    func tick(_ now: Date = .now) {
        guard isOn else { return }
        // Away from the screen it ends at the return: the sound that waits must get its text first.
        if isActive, watch.isOver(now: now) { return stop(now: now, byPerson: false) }
        if isActive { hear(now, waits: true) }
        show(now)
        updateScreen(now)
        if now.timeIntervalSince(saved?.at ?? .distantPast) >= Self.saveEvery { save(now) }
    }

    // MARK: The engine

    private func hear(_ now: Date, waits: Bool) {
        for chunk in waiting where track.add(chunk) {
            heard = DateInterval(start: min(heard?.start ?? chunk.start, chunk.start), end: max(heard?.end ?? chunk.end, chunk.end))
        }
        waiting = []
        for event in track.play(now, waits: waits) { queue.yield(.event(event)) }
    }

    private func run(_ work: Work) async {
        switch work {
        case .event(.ended(let id, let now)):
            await scribe.handle(.ended(id, now))
            save(now)
            note("live: ended")
            isEnding = false
            if changesDevice {
                changesDevice = false
                start(opensPage: false)
            }
            if !isOn {
                look()
                turned()
            }
        case .event(let event): await scribe.handle(event)
        case .newEngine: await scribe.changeLanguages()
        case .pause(let time):
            await scribe.pause()
            save(.now)
            time.end()
        }
    }

    // MARK: What the screen shows

    /// After the end, the scribe has no lines any more, and the page keeps the last ones.
    private func showText() {
        guard scribe.session?.id == session else { return }
        (lines, changing) = (left(scribe.finished), left(scribe.changing))
        if engine != scribe.engine {
            engine = scribe.engine
            if engine == .stopped || engine == .noModel { note("live: no text, the engine \(engine == .stopped ? "stopped" : "has no language file")") }
        }
    }

    private func left(_ lines: [LiveLine]) -> [LiveLine] { lines.filter { line in !deleted.contains { $0.device == device?.id && $0.span.start <= line.start && line.start < $0.span.end } } }

    /// What became of the recording, after Stop.
    var after: String { device?.after() ?? "" }

    private func show(_ now: Date, isNew: Bool = false) {
        let new = watch.state(now: now, isConnected: device?.isConnected() ?? true), words = device?.says(new) ?? LiveSays()
        if words != says { says = words }
        guard new != state || isNew else { return }
        state = new
        note("live: \(Self.logName(new))")
    }

    /// The log is compared over time, so the old names stay.
    static func logName(_ state: LiveWatch.State) -> String {
        switch state {
        case .live: "live"
        case .waiting, .noNewAudio: "no new audio"
        case .olderFirst(let minutes): "catching up: about \(minutes) min of older audio"
        case .wrongClock: "the clock of the pendant is wrong"
        case .noPendant: "no pendant"
        }
    }

    private func updateScreen(_ now: Date) { keepScreenOn(isOn && isPageVisible && now.timeIntervalSince(lastSound) < Self.screenStaysOn) }

    // MARK: The draft

    private func save(_ now: Date) {
        let all = lines + changing
        guard let device, let heard, all != saved?.lines ?? [] else { return }
        saved = (all, now)
        let words = all.filter { !$0.isGap }.map { QuickText.Line(id: $0.id, start: $0.start, end: $0.end, text: $0.text) }
        device.keep(LiveText(lines: words, heard: heard, pages: pages, madeAt: now))
    }
}
