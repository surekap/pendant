import Combine
import Domain
import Foundation
import PendantKit

/// What the bar and the page say while a device gives the sound.
struct LiveSays: Equatable {
    var title = ""
    var detail: String?
    /// Sound comes, and it gets its text.
    var isLive = false
    /// What happens with the recording at Stop.
    var recording = ""
}

/// The live text of one session until now, for the recording of the device.
struct LiveText {
    let lines: [QuickText.Line]
    /// The clock of the sound that the engine got.
    let heard: DateInterval
    /// Only of a device that gives pages.
    let pages: (first: PendantPageIdentity, last: PendantPageIdentity)?
    let madeAt: Date
}

/// A device whose sound can get live text. To add one: make it here, put it into `AppModel.liveDevices`, and give its sound
/// to `Live.take`. The screens know no device by its name.
@MainActor
struct LiveDevice: Identifiable {
    /// Saved as the last choice.
    let id: String
    let name: String
    /// The person can choose it.
    var isThere: () -> Bool = { true }
    var isConnected: () -> Bool = { true }
    var says: (LiveWatch.State) -> LiveSays
    /// What became of the recording after Stop.
    var after: () -> String = { "" }
    /// Nil when its sound comes. Or else, in plain words, why not.
    var begin: @MainActor () async -> String? = { nil }
    /// `byPerson`: with Stop, or with the choice of another device.
    var end: (_ byPerson: Bool) -> Void = { _ in }
    /// Empty lines: the text was deleted.
    var keep: (LiveText) -> Void = { _ in }
}

// MARK: The Pendant

extension LiveDevice {
    static let pendantID = "pendant"

    /// It records by itself, also without live text.
    static func pendant(isThere: @escaping () -> Bool, isConnected: @escaping () -> Bool, keep: @escaping (QuickText) -> Void) -> LiveDevice {
        LiveDevice(id: pendantID, name: "Pendant", isThere: isThere, isConnected: isConnected, says: pendantSays, after: { "Your recording goes on." }, keep: { text in
            guard let pages = text.pages else { return }
            keep(QuickText(id: QuickText.liveMark + PageName.text(for: pages.first), pages: pages.first == pages.last ? [pages.first] : [pages.first, pages.last],
                           start: text.heard.start, through: text.heard.end, language: "live", madeAt: text.madeAt, lines: text.lines))
        })
    }

    static func pendantSays(_ state: LiveWatch.State) -> LiveSays {
        let (title, detail): (String, String?) = switch state {
        case .live: ("Live", nil)
        case .waiting: ("Waiting for speech", "The text comes a few seconds after somebody speaks.")
        case .noNewAudio: ("No new sound", "No new sound comes from the Pendant. The text goes on when somebody speaks.")
        case .olderFirst(let minutes): ("Older sound comes first", "The Pendant still sends sound from about \(minutes) min ago. The live text starts after it.")
        case .wrongClock: ("The clock of the Pendant is wrong", "The iPhone cannot tell which sound is new. Your recording goes on.")
        case .noPendant: ("The Pendant is not connected", "Hold it near the iPhone. The text goes on when it is back.")
        }
        return LiveSays(title: title, detail: detail, isLive: state == .live, recording: "The Pendant keeps recording after Stop.")
    }
}

// MARK: The glasses

extension LiveDevice {
    static let glassesID = "glasses"

    /// Their sound comes from a personal note. When none runs, the live text begins one.
    static func glasses(_ glasses: Glasses, clips: ClipTexts) -> LiveDevice {
        LiveDevice(id: glassesID, name: Glasses.device, isThere: { glasses.headset != nil }, says: { _ in glasses.liveSays },
                   after: { glasses.isOn ? "Your personal note goes on." : glasses.liveNote != nil && glasses.seconds > 0 ? "Your personal note is saved." : "" },
                   begin: { await glasses.beginForLive() }, end: { glasses.endForLive(byPerson: $0) },
                   keep: { if let note = glasses.liveNote { clips.keep(live: $0.lines, from: $0.heard.start, of: note) } })
    }
}

extension Glasses {
    var liveSays: LiveSays {
        let title = isOn ? Self.text(state, isSilent: isSilent, wasHeard: wasHeard) : Self.text(.starting, isSilent: false)
        var says = LiveSays(title: title, recording: isForLive || !isOn ? "The sound is also saved as a personal note. Stop ends both." : "Your personal note goes on after Stop.")
        switch state {
        case .off, .starting: says.detail = "The text comes a few seconds after you speak."
        case .recording where !isSilent: (says.title, says.isLive) = ("Live", true)
        case .recording: says.detail = wasHeard ? "The text goes on when you speak." : "Speak. If this stays, stop and try again."
        case .paused: says.detail = "The text goes on when their sound is back. The sound until now is saved."
        }
        return says
    }
}

// MARK: The app

extension AppModel {
    /// The order on the screen. The first one that is there is the choice of a person who never chose.
    func liveDevices() -> [LiveDevice] {
        [.pendant(isThere: { [weak self] in self?.step == .collect || MadeUpLiveStart.isOn }, isConnected: { [weak self] in self?.collector?.client.state == .ready || MadeUpLiveStart.isOn },
                  keep: { [quick] in quick.keep(live: $0) }),
         .glasses(glasses, clips: clips)]
    }

    /// A device came or went. The values tell it before the change, so the look comes after it.
    func watchLiveDevices(_ live: Live) {
        let look = { [weak live] in _ = Task { live?.look() } }
        $step.removeDuplicates().sink { _ in look() }.store(in: &liveWatching)
        glasses.$headset.removeDuplicates().sink { _ in look() }.store(in: &liveWatching)
        live.look()
    }
}
