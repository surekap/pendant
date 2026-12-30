import Domain
import PendantKit
import UIKit

/// If this iPhone has the pages for a draft.
enum QuickPages: Equatable { case looking, missing, there(QuickJob) }

extension AppModel {
    /// One for all drafts.
    static func makeQuickEngine() -> TurnEngine {
        #if targetEnvironment(simulator)
        if let engine = MadeUpQuickEngine() { return TurnEngine(engine) }
        #endif
        return TurnEngine(AppleQuickEngine())
    }

    func makeLive() -> Live {
        let live = Live(transcriber: Self.makeLiveEngine()) { [engine, weak self] in
            await self?.assistant.quiet()
            await engine.idle()
            guard case .ready(let name) = await engine.language() else { return [] }
            return [LiveRecognizer(locale: name, languages: ["en"])]
        }
        live.note = { [journal] in journal.note($0) }
        live.devices = liveDevices()
        watchLiveDevices(live)
        live.keepScreenOn = { if UIApplication.shared.isIdleTimerDisabled != $0 { UIApplication.shared.isIdleTimerDisabled = $0 } }
        live.turned = { [weak self, weak live, quick, clips] in
            if live?.isBusy == true { self?.assistant.makeWay() }
            quick.holdChanged()
            clips.lookAgain()
        }
        quick.isHeld = { [weak self, weak live] in live?.isBusy == true || self?.assistant.isHearing == true }
        languageCame = quick.$language.removeDuplicates().sink { [weak live] in if case .ready = $0 { live?.newEngine() } }
        #if targetEnvironment(simulator)
        MadeUpLiveStart.run(live)
        #endif
        return live
    }

    private static func makeLiveEngine() -> any LiveTranscriber {
        #if targetEnvironment(simulator)
        MadeUpLiveEngine()
        #else
        AppleLiveTranscriber(endLimit: .seconds(25)) // iOS gives about 30 seconds after the app left the screen
        #endif
    }

    func turnOnDrafts() {
        Task {
            await quick.turnOn()
            lookForDraft()
        }
    }

    /// This reads all pages of the recording. Nil when it was cancelled, and when nobody wants drafts.
    func quickPages(of recording: LibraryRecording) async -> QuickPages? {
        guard quick.isOn == true, let ledger, QuickRules.waits(recording) != nil else { return nil }
        let look = Task.detached(priority: .utility) { QuickJob(recording, in: ledger) }
        let job = await withTaskCancellationHandler { await look.value } onCancel: { look.cancel() }
        return Task.isCancelled ? nil : job.map(QuickPages.there) ?? .missing
    }

    /// The Mac imported the recording that plays: the same sound now belongs to the Mac's recording.
    func followThePlayer() {
        guard let one = playingLocal, player.id == one.id, !library.local.contains(where: { $0.id == one.id }),
              let recording = QuickRules.recording(of: one, in: library.recordings) else { return }
        player.became(recording.id.uuidString)
    }

    /// Removes the drafts that nothing needs, and gives the newest recording to the maker.
    func lookForDraft() {
        if library.hasLibrary, !quick.texts.isEmpty { quick.clean(recordings: library.recordings, imported: library.importedPages) }
        guard quick.isOn == true else { return }
        let isCopying = collector?.progress != nil
        switch QuickRules.newest(library.recordings, library.local) {
        case nil, .sound, .file: quick.look(newest: nil, isCopying: isCopying)
        case .local(let one): quick.look(newest: QuickJob(one), isCopying: isCopying)
        case .recording(let one):
            guard let ledger, let span = QuickRules.waits(one), !QuickRules.isCovered(span, by: quick.texts) else { return quick.look(newest: nil, isCopying: isCopying) }
            let key = "\(one.id) \(span) \(ledger.recordCount)"
            if let newestQuick, newestQuick.key == key { return quick.look(newest: newestQuick.job, isCopying: isCopying) }
            // The pages of the Pendant go first. To look for the sound reads many files.
            guard !isCopying, !quick.mustWait else { return quick.look(newest: nil, isCopying: isCopying) }
            guard !isFindingQuick else { return }
            isFindingQuick = true
            Task {
                let job = await Task.detached(priority: .utility) { QuickJob(one, in: ledger) }.value
                (newestQuick, isFindingQuick) = ((key, job), false)
                quick.look(newest: job, isCopying: collector?.progress != nil)
            }
        }
    }
}
