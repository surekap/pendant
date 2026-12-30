import AVFAudio
import Foundation
import PendantKit
import UIKit
import UserNotifications

extension Storage {
    /// The sound of the glasses. It is not in the folder of the Pendant pages. `SoundLink` sends copies to the inbox of the Mac.
    static let glasses = notes.appendingPathComponent("glasses", isDirectory: true)
    /// Files for the player and for sharing. They are copies.
    static let glassesFiles = FileManager.default.temporaryDirectory.appendingPathComponent("glasses-files", isDirectory: true)
}

/// The one message of iOS that a recording can have at a time.
enum GlassesNotice: Equatable {
    case none, needsTheApp
    /// Given to iOS at the begin of a pause, because the app may not run at its end.
    case endsAfterPause
    /// It ended, and nobody asked for that.
    case ended(MicrophoneRecorder.Ended)

    var text: String {
        switch self {
        case .none: ""
        case .needsTheApp: "Your personal note stopped. Open Chinwaggle to go on."
        case .endsAfterPause: Self.ended(.pauseTooLong).text
        case .ended(let reason): Glasses.text(reason) ?? ""
        }
    }

    private static let id = "glasses", calls = DispatchQueue(label: "Phone.glassesNotice") // see `Notifier.calls`

    static func give(_ notice: GlassesNotice) {
        calls.async {
            let center = UNUserNotificationCenter.current()
            center.removePendingNotificationRequests(withIdentifiers: [id])
            center.removeDeliveredNotifications(withIdentifiers: [id])
            guard notice != .none else { return }
            let content = UNMutableNotificationContent()
            content.title = "Chinwaggle"
            content.body = notice.text
            content.sound = .default
            let trigger = notice == .endsAfterPause ? UNTimeIntervalNotificationTrigger(timeInterval: 600, repeats: false) : nil
            center.add(UNNotificationRequest(identifier: id, content: content, trigger: trigger))
        }
    }
}

/// Records with the glasses, for the screen. `MicrophoneRecorder` decides; this asks the person, and shows it.
/// The recordings stay on this iPhone, also when the Mac has them.
@MainActor
final class Glasses: ObservableObject {
    static let headsetKey = "Glasses.headset"

    @Published private(set) var state = MicrophoneRecorder.State.off
    @Published private(set) var seconds: TimeInterval = 0
    @Published private(set) var level: Float = 0
    @Published private(set) var isSilent = false
    /// The tag of its recordings.
    static let device = "Glasses"
    var wasHeard: Bool { recorder.wasHeard }
    /// A test: iOS takes the sound as in a phone call.
    static let callModeKey = "Glasses.callMode"
    @Published private(set) var recordings: [SoundRecording] = []
    /// The person must say which of them are the glasses.
    @Published var choices: [Headset]?
    @Published var problem: String?
    /// A share or a deletion did not work. It shows on each screen, because the person can be in a search or on a page.
    @Published var failure: String?
    /// Recordings whose files are here, and no part of them can be read. They are not in the list.
    @Published private(set) var unreadable = 0
    /// The share sheet is open with this file.
    @Published var shared: SharedSound?
    /// Its file for the share sheet is being made.
    @Published private(set) var preparing: UUID?
    @Published private(set) var headset: Headset?
    var isOn: Bool { state != .off }
    var note: (String) -> Void = { _ in }
    /// The closed recordings, after each look at the disk.
    var looked: ([SoundRecording], SoundPartStore) -> Void = { _, _ in }
    /// It began or ended.
    var turned: () -> Void = {}
    /// Before a recording is deleted. After an error, it is not deleted.
    var willDelete: (UUID) throws -> Void = { _ in }
    /// The person deleted a recording here.
    var deleted: () -> Void = {}
    /// The recording that has no end yet.
    var running: UUID? { recorder.recording }
    /// The live text began this note, so its bar and its Stop stand for both.
    @Published private(set) var isForLive = false
    /// The note that the last live text came from.
    private(set) var liveNote: UUID?
    /// A copy of the sound that the recorder took.
    var sound: (SoundBuffer) -> Void = { _ in }
    /// The person deleted this one, here or on the Mac.
    var goes: (SoundRecording) -> Void = { _ in }
    /// Before the microphone goes on.
    var willStart: () -> Void = {}

    private let microphone: any MicrophoneInput
    let store: SoundPartStore
    private let settings: UserDefaults
    private let freeSpace: @Sendable () -> Int64?
    /// The files for the player are copies, so they can use more space than a recording. The app itself needs the rest.
    nonisolated static let leastSpaceForFiles: Int64 = 200_000_000
    private let askPermission: () async -> Bool
    private let notify: (GlassesNotice) -> Void
    private let recorder: MicrophoneRecorder
    private var ticking: Task<Void, Never>?
    private var isOpen = false, isAsking = false
    private var notice = GlassesNotice.none

    init(microphone: any MicrophoneInput = GlassesMicrophone(), folder: URL = Storage.glasses, settings: UserDefaults = .standard,
         freeSpace: @escaping @Sendable () -> Int64? = { FreeDisk.bytes(at: Storage.notes) },
         askPermission: @escaping () async -> Bool = { await AVAudioApplication.requestRecordPermission() }, notify: @escaping (GlassesNotice) -> Void = GlassesNotice.give) {
        (self.microphone, self.settings, self.freeSpace, self.askPermission, self.notify) = (microphone, settings, freeSpace, askPermission, notify)
        store = SoundPartStore(folder: folder)
        recorder = MicrophoneRecorder(input: microphone, store: store, freeSpace: freeSpace, clock: { GlassesClock.now })
        recorder.changed = { [weak self] in self?.show() }
        recorder.closed = { [weak self] in Task { await self?.look() } }
        recorder.note = { [weak self] in self?.note($0) }
        recorder.copy = { [weak self] sound in DispatchQueue.main.async { MainActor.assumeIsolated { self?.sound(sound) } } } // in order
        (microphone as? GlassesMicrophone)?.note = { [weak self] in self?.note($0) }
    }

    /// After the first unlock. The app ended during a recording that has no end.
    func open() async {
        guard !isOpen else { return }
        headset = (settings.data(forKey: Self.headsetKey)).flatMap { try? JSONDecoder().decode(Headset.self, from: $0) }
        let store = store
        await Task.detached(priority: .userInitiated) {
            try? store.closeOpenRecordings()
            try? FileManager.default.removeItem(at: Storage.glassesFiles)
        }.value
        await look()
        isOpen = true
        notify(.none) // of a run before
    }

    private func look() async {
        let store = store
        let running = recorder.recording
        let (found, unreadable) = await Task.detached(priority: .userInitiated) {
            let found = store.recordings(), known = Set(found.map(\.id) + [running].compactMap { $0 })
            let others = ((try? FileManager.default.contentsOfDirectory(atPath: store.folder.path)) ?? []).compactMap(UUID.init(uuidString:)).filter { !known.contains($0) }
            return (found, others.count { id in
                let files = store.files(of: id)
                return !files.isEmpty && files.allSatisfy { store.part(in: $0, of: id) == nil }
            })
        }.value
        recordings = found.filter { $0.id != recorder.recording }
        self.unreadable = unreadable
        looked(recordings, store)
    }

    // MARK: The button

    /// `asks`: the screen can ask which headset are the glasses.
    func press(asks: Bool = true) async {
        guard isOpen, !isOn, !isAsking else { return }
        isAsking = true
        defer { isAsking = false }
        problem = nil
        guard await askPermission() else {
            problem = "The app may not use the microphone. Allow it in Settings > Apps > Chinwaggle > Microphone."
            return
        }
        willStart() // to look for headsets already changes the sound of the iPhone
        let connected = (try? microphone.headsets()) ?? []
        if let headset, connected.contains(where: { $0.id == headset.id }) { return begin(headset) }
        microphone.end()
        if connected.isEmpty || !asks { problem = "Connect your glasses in Settings > Bluetooth, and put them on." } else { choices = connected }
    }

    func choose(_ headset: Headset) {
        choices = nil
        self.headset = headset
        settings.set(try? JSONEncoder().encode(headset), forKey: Self.headsetKey)
        begin(headset)
    }

    /// The next press asks again.
    func forgetHeadset() {
        guard !isOn else { return }
        headset = nil
        settings.removeObject(forKey: Self.headsetKey)
    }

    private func begin(_ headset: Headset) {
        guard isOpen, !isOn else { return }
        willStart()
        recorder.start(headset.id)
        guard recorder.isOn else { return }
        ticking = Task { [weak self] in
            while !Task.isCancelled, let self, isOn {
                recorder.tick()
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    func stop() async { await recorder.stop() }

    /// A note that runs already is used as it is. Nil: a note runs now.
    func beginForLive() async -> String? {
        liveNote = nil
        if !isOn {
            await press(asks: false)
            guard isOn else { return problem ?? "The glasses are not ready. Try again." }
            isForLive = true
        }
        liveNote = running
        return nil
    }

    func endForLive(byPerson: Bool) {
        guard isForLive else { return }
        isForLive = false
        if byPerson { Task { await stop() } }
    }

    func appOpened() { recorder.appOpened() }

    private func show() {
        let old = state
        if state != recorder.state { state = recorder.state }
        if Int(seconds) != Int(recorder.seconds) || !isOn { seconds = recorder.seconds }
        if abs(level - recorder.level) > 0.05 { level = recorder.level }
        if isSilent != recorder.isSilent { isSilent = recorder.isSilent }
        if let text = recorder.lastEnd.flatMap(Self.text) { if !isOn, problem != text { problem = text } }
        guard old != state else { return }
        if state == .off { isForLive = false }
        if old == .off || state == .off { turned() }
        if (old == .starting && state == .recording) || state == .off { UINotificationFeedbackGenerator().notificationOccurred(.success) }
        let new: GlassesNotice? = switch state {
        case .paused(.needsTheApp): .needsTheApp
        // The message at the end of a pause stays. A try to go on does not begin its 10 minutes again.
        case .paused: notice == .none ? .endsAfterPause : nil
        case .off:
            switch recorder.lastEnd {
            // iOS gives the message that was planned at the begin of the pause.
            case .pauseTooLong where notice == .endsAfterPause: nil
            case .pauseTooLong?, .noSpace?, .cannotSave?: old == .starting ? GlassesNotice.none : .ended(recorder.lastEnd!)
            default: GlassesNotice.none
            }
        case .recording: GlassesNotice.none
        case .starting: nil
        }
        if let new {
            notice = new
            notify(new)
        }
        if state == .off { notice = .none }
    }

    // MARK: The recordings

    /// The sound as a WAV file, without the pauses.
    func wav(_ recording: SoundRecording, playing: URL? = nil) async throws -> URL {
        let store = store, freeSpace = freeSpace
        return try await Task.detached(priority: .userInitiated) {
            let folder = Storage.glassesFiles, fm = FileManager.default, name = Self.fileName(recording.start), file = folder.appendingPathComponent(name)
            if recording.isClosed, fm.fileExists(atPath: file.path) { return file }
            // They are large. Another app can still read one that was shared just now.
            for old in (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.creationDateKey])) ?? [] where old.lastPathComponent != playing?.lastPathComponent {
                if let made = try? old.resourceValues(forKeys: [.creationDateKey]).creationDate, made.timeIntervalSinceNow < -600 { try? fm.removeItem(at: old) }
            }
            if let free = freeSpace(), free - SoundPartStore.exportBytes(recording.audio) < Self.leastSpaceForFiles {
                throw PlayerProblem(text: "The iPhone has not enough free space to play this now.")
            }
            return try store.export(recording.id, to: folder, name: name)
        }.value
    }

    /// Opens the share sheet with the sound.
    func share(_ recording: SoundRecording, playing: URL?, allowed: () -> Bool) async {
        guard allowed(), preparing == nil else { return }
        preparing = recording.id
        defer { preparing = nil }
        do {
            let file = try await wav(recording, playing: playing)
            guard allowed() else { return }
            shared = SharedSound(file: file)
        } catch {
            failure = (error as? PlayerProblem)?.text ?? "The sound of this recording cannot be shared."
        }
    }

    /// A person deleted these on the Mac. Many of them were never here.
    func deletedOnTheMac(_ ids: Set<UUID>) async {
        let store = store, running = running
        recordings.filter { ids.contains($0.id) }.forEach(goes)
        let done = await Task.detached(priority: .userInitiated) {
            ids.filter { $0 != running && !store.files(of: $0).isEmpty }.map { (try? store.delete($0)) != nil }
        }.value
        guard !done.isEmpty else { return }
        note("glasses: recordings were deleted on the Mac=\(done.count) ok=\(!done.contains(false))")
        await look()
    }

    /// The person was asked. This can be the only copy.
    func delete(_ recording: SoundRecording) async {
        do { try willDelete(recording.id) } catch {
            note("glasses: a deletion could not be noted: \(ErrorKind.name(error))")
            failure = "The recording could not be deleted. Look at the free space, and try again."
            return
        }
        let store = store
        let isDone = await Task.detached(priority: .userInitiated) {
            try? FileManager.default.removeItem(at: Storage.glassesFiles.appendingPathComponent(Self.fileName(recording.start)))
            return (try? store.delete(recording.id)) != nil
        }.value
        if isDone { goes(recording) } else { failure = "The recording could not be deleted. Try again." }
        note("glasses: a recording was deleted by the person ok=\(isDone)")
        await look()
        deleted()
    }

    // MARK: Texts

    static func text(_ state: MicrophoneRecorder.State, isSilent: Bool, wasHeard: Bool = false) -> String {
        switch state {
        case .off: "Off"
        case .starting: "Connecting to the glasses"
        case .recording: !isSilent ? "Recording a personal note" : wasHeard ? "Nothing heard for some seconds" : "No sound from the glasses"
        case .paused(.notConnected): "Paused: the glasses are not connected"
        case .paused(.interrupted): "Paused: a call or another app has the microphone"
        case .paused(.needsTheApp): "Paused: open Chinwaggle to go on"
        }
    }

    nonisolated static func text(_ end: MicrophoneRecorder.Ended) -> String? {
        switch end {
        case .person: nil
        case .noHeadset: "Connect your glasses in Settings > Bluetooth, and put them on."
        case .notTheHeadset: "The iPhone did not use the microphone of the glasses, so nothing was recorded. Try again."
        case .refused: "The iPhone did not give the microphone. Is there a call? Try again after it."
        case .pauseTooLong: "Your personal note ended after a pause of 10 minutes. The sound before it is saved."
        case .noSpace: "The iPhone has less than 1 GB of free space, so the glasses do not record. What was recorded is saved."
        case .cannotSave: "The sound of the glasses could not be saved, so the recording ended. The parts before it are saved."
        }
    }

    nonisolated static func fileName(_ start: Date, zone: TimeZone = .current) -> String {
        let format = DateFormatter()
        (format.locale, format.timeZone, format.dateFormat) = (Locale(identifier: "en_US_POSIX"), zone, "yyyy-MM-dd HH.mm.ss.SSS")
        return "Glasses \(format.string(from: start)).wav"
    }
}
