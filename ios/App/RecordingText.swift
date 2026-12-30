import Domain
import Foundation

extension QuickShare {
    /// All text of a recording, for the person: the text of the Mac, and then the draft of the rest with its mark. Nil when there is none.
    static func text(of recording: LibraryRecording, drafts: [QuickText.Line], calendar: Calendar = .current) -> String? {
        guard !recording.isPrivate else { return nil }
        let written = recording.visibleSegments, draft = text(drafts, calendar: calendar)
        guard !written.isEmpty else { return draft }
        let day = DateFormatter()
        (day.locale, day.timeZone, day.dateFormat) = (Locale(identifier: "en_GB"), calendar.timeZone, "EEEE d MMMM yyyy")
        let lines = written.map { line in "\(ClockTime.clock(recording.wallClock(atOffset: line.startTime), calendar: calendar)) \(line.speaker.map { recording.speakerName($0) + ": " } ?? "")\(line.text)" }
        return ([recording.title, day.string(from: recording.startedAt), ""].filter { $0 != "" || !recording.title.isEmpty } + lines).joined(separator: "\n") + (draft.map { "\n\n" + $0 } ?? "")
    }
}
