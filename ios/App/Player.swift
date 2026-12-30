import AVFoundation
import Domain
import MediaPlayer
import PendantKit

/// The sound files that were played here, so that they play again without the Mac.
struct AudioCache {
    static let days: TimeInterval = 30 * 86_400
    let folder: URL

    /// The recording can grow on the Mac. Then its file here has an old name.
    func file(_ recording: LibraryRecording) -> URL {
        folder.appendingPathComponent("\(recording.id.uuidString)-\(Int((recording.audioChangedAt ?? recording.endedAt ?? recording.startedAt).timeIntervalSince1970)).m4a")
    }

    func saved(_ recording: LibraryRecording, at now: Date = .now) -> URL? {
        let file = file(recording)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: file.path) // the last use
        return file
    }

    func keep(_ temporary: URL, for recording: LibraryRecording) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = file(recording)
        try? FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: temporary, to: file)
        return file
    }

    /// Removes what was not played for 30 days. These are copies: the pages and the Mac still have the sound.
    func clean(at now: Date = .now) {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for file in files {
            guard let date = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, now.timeIntervalSince(date) > Self.days else { continue }
            try? FileManager.default.removeItem(at: file)
        }
    }
}

/// The pages of a recording of the Mac, when this iPhone has all of them.
enum OwnPages {
    static func of(_ recording: LibraryRecording, in ledger: PendantPageLedger) -> [PendantPageIdentity]? { read(recording, in: ledger)?.map(\.page) }

    /// Also nil when the task was cancelled.
    static func read(_ recording: LibraryRecording, in ledger: PendantPageLedger) -> [(page: PendantPageIdentity, fact: LocalRecordings.Fact)]? {
        guard let key = recording.pendantEncounterKey, let endedAt = recording.endedAt, let parser = try? FlashPageParser() else { return nil }
        let all = ledger.records.map(\.identity).sorted { ($0.pageIndex, $0.sequence) < ($1.pageIndex, $1.sequence) }
        guard let first = all.firstIndex(where: { $0.stableKey == key }) else { return nil }
        var found: [(page: PendantPageIdentity, fact: LocalRecordings.Fact)] = []
        for page in all[first...] {
            guard !Task.isCancelled, let file = try? ledger.rawPageURL(for: page), let data = try? Data(contentsOf: file), let content = try? parser.decode(data) else { return nil }
            if let time = content.timestamp, Date(timeIntervalSince1970: Double(time) / 1_000) > endedAt.addingTimeInterval(0.01) { return found.isEmpty ? nil : found }
            if let last = found.last, page.pageIndex > last.page.pageIndex + 1 { return nil } // a page is missing
            found.append((page, LocalRecordings.fact(of: content, identity: page)))
        }
        return found.isEmpty ? nil : found
    }
}

/// Plays one recording at a time, also while the iPhone is locked.
@MainActor
final class Player: NSObject, ObservableObject {
    static let speeds: [Float] = [1, 1.25, 1.5, 2]
    /// The recording that is loaded or is being loaded.
    @Published private(set) var id: String?
    @Published private(set) var isLoading = false
    @Published private(set) var isPlaying = false
    @Published private(set) var time: TimeInterval = 0
    @Published private(set) var length: TimeInterval = 0
    @Published var problem: String?
    @Published var speed: Float = 1 { didSet { if isPlaying { sound?.rate = speed }; tellTheSystem() } }

    /// Why nothing may play now. Playing would take the sound route from a recording.
    var block: () -> String? = { nil }
    private var sound: AVAudioPlayer?
    var file: URL? { sound?.url }
    private var ticking: Task<Void, Never>?
    private var loading: Task<Void, Never>?
    private var title = "", version = ""
    @Published private var otherID: String?
    private var hasCommands = false

    /// The recording that the sound belongs to now, after the import of the Mac.
    func became(_ id: String) { if self.id != nil, otherID != id { otherID = id } }
    /// If the loaded sound is of this recording.
    func isPlaying(from id: String) -> Bool { self.id == id || (self.id != nil && otherID == id) }

    /// `file` finds the sound. It can take some time. `version`: a place is only right in the sound that has it, so a
    /// recording that grew is loaded again for a place, but not when the person only goes on.
    func play(_ id: String, version: String = "", title: String, from start: TimeInterval? = nil, file: @escaping @MainActor () async throws -> URL) {
        if let reason = block() { return problem = reason }
        if self.id == id, sound != nil, start == nil || self.version == version {
            if let start { seek(to: start) }
            return resume()
        }
        stop()
        (self.id, self.version, self.title, isLoading, problem) = (id, version, title, true, nil)
        loading = Task {
            do {
                let url = try await file()
                guard !Task.isCancelled else { return }
                let new = try AVAudioPlayer(contentsOf: url)
                new.enableRate = true
                new.delegate = self
                guard new.prepareToPlay() else { throw MacError.problem("audio") }
                (sound, length, isLoading) = (new, new.duration, false)
                if let start { seek(to: start) }
                resume()
            } catch {
                guard !Task.isCancelled else { return }
                isLoading = false
                self.id = nil
                problem = (error as? PlayerProblem)?.text ?? "The sound of this recording cannot be played."
            }
        }
    }

    func resume() {
        guard let sound else { return }
        if let reason = block() { return problem = reason }
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            problem = "Another app is using the sound."
            return
        }
        sound.rate = speed
        isPlaying = sound.play()
        addCommands()
        tellTheSystem()
        ticking?.cancel()
        ticking = Task { [weak self] in
            while !Task.isCancelled, let self, let sound = self.sound {
                self.time = sound.currentTime
                // A call or another app can stop it.
                if self.isPlaying != sound.isPlaying { self.isPlaying = sound.isPlaying; self.tellTheSystem() }
                guard sound.isPlaying else { return }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    func pause() {
        sound?.pause()
        isPlaying = false
        tellTheSystem()
    }

    func stop() {
        loading?.cancel()
        ticking?.cancel()
        sound?.stop()
        (sound, id, otherID, isLoading, isPlaying, time, length) = (nil, nil, nil, false, false, 0, 0)
        if hasCommands { MPNowPlayingInfoCenter.default().nowPlayingInfo = nil }
    }

    func seek(to new: TimeInterval) {
        guard let sound else { return }
        sound.currentTime = min(max(0, new), max(0, sound.duration - 0.1))
        time = sound.currentTime
        tellTheSystem()
    }

    func skip(_ seconds: TimeInterval) { seek(to: time + seconds) }

    private func tellTheSystem() {
        guard sound != nil else { return }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: title, MPMediaItemPropertyPlaybackDuration: length,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: sound?.currentTime ?? 0, MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Double(speed) : 0,
        ]
    }

    private func addCommands() {
        guard !hasCommands else { return }
        hasCommands = true
        let center = MPRemoteCommandCenter.shared()
        func add(_ command: MPRemoteCommand, _ action: @escaping @MainActor @Sendable (Player) -> Void) {
            // The system may call this on any thread.
            command.addTarget { @Sendable [weak self] _ in
                Task { @MainActor in if let self { action(self) } }
                return .success
            }
        }
        center.skipForwardCommand.preferredIntervals = [15]
        center.skipBackwardCommand.preferredIntervals = [15]
        add(center.playCommand) { $0.resume() }
        add(center.pauseCommand) { $0.pause() }
        add(center.skipForwardCommand) { $0.skip(15) }
        add(center.skipBackwardCommand) { $0.skip(-15) }
    }
}

extension Player: AVAudioPlayerDelegate {
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            isPlaying = false
            time = 0
            tellTheSystem()
        }
    }
}

/// Why there is no sound, for the screen.
struct PlayerProblem: Error { let text: String }

extension AppModel {
    func play(_ recording: LibraryRecording, from start: TimeInterval? = nil) {
        player.play(recording.id.uuidString, version: AudioCache(folder: Storage.audio).file(recording).lastPathComponent, title: recording.title, from: start) { [weak self] in
            guard let self else { throw PlayerProblem(text: "The app is closing.") }
            return try await self.sound(of: recording)
        }
    }

    func play(_ recording: LocalRecording, from line: QuickText.Line) {
        guard let ledger else { return play(recording) }
        Task {
            let anchors = await Task.detached(priority: .userInitiated) { (try? QuickSound.clock(of: recording.pages, in: ledger).anchors) ?? [] }.value
            play(recording, from: QuickSound.place(of: line, in: anchors))
        }
    }

    func play(_ recording: LocalRecording, from start: TimeInterval? = nil) {
        playingLocal = recording
        player.play(recording.id, version: "\(recording.pages.count) \(recording.end)", title: "Waiting for text", from: start) { [weak self] in
            guard let self, let ledger = self.ledger else { throw PlayerProblem(text: "The stored pages are not open yet. Try again in a moment.") }
            return try await self.export(recording.pages, ledger)
        }
    }

    private func export(_ pages: [PendantPageIdentity], _ ledger: PendantPageLedger) async throws -> URL {
        let playing = player.file
        return try await Task.detached(priority: .userInitiated) { try LocalRecordings.export(pages, from: ledger, to: Storage.ownAudio, playing: playing) }.value
    }

    /// First the saved file, then the Mac, whose sound fits its text exactly. If the Mac is not there: the pages on this iPhone.
    private func sound(of recording: LibraryRecording) async throws -> URL {
        let cache = AudioCache(folder: Storage.audio), own = glasses.recordings.first { $0.id == recording.id }
        // The same parts give the same sound, so its text fits.
        if let own, SoundLink.fits(own.audio, recording) { return try await glasses.wav(own, playing: player.file) }
        if let file = cache.saved(recording) { return file }
        var reason = "Link the Mac first."
        if let link = uploader?.link {
            do {
                if let file = try await MacClient(link).audio(recording.id) { return try cache.keep(file, for: recording) }
                reason = "The Mac has no sound for this recording."
            } catch let error as MacError {
                reason = error.text
            }
        }
        // With other times, a tap on a line would play another place.
        if let own, recording.transcriptSegments.isEmpty { return try await glasses.wav(own, playing: player.file) }
        if let ledger {
            let pages = await Task.detached(priority: .userInitiated) { OwnPages.of(recording, in: ledger) }.value
            if let pages { return try await self.export(pages, ledger) }
        }
        throw PlayerProblem(text: "The sound is not on this iPhone. \(reason)")
    }
}
