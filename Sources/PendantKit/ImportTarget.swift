import Domain
import Foundation

/// Where the audio of one encounter goes in the library.
public enum ImportTarget: Equatable, Sendable {
    /// This recording has it already, or takes it because it has grown. `leftovers` are other recordings whose audio is
    /// now in the same encounter: they keep their rows, and are noted as merged.
    case existing(LibraryRecording, leftovers: [LibraryRecording])
    /// Some recording has exactly this audio.
    case nothingToDo
    case new
}

extension PendantLibraryExportedSession {
    /// Where the library keeps the audio of this encounter.
    public var mediaRelativePath: String { "PendantAudio/\(archiveID).wav.export/audio.wav" }

    /// A recording whose audio was deleted on purpose is just its text now: it takes no new audio. Its pages are in the
    /// list of deleted pages, so what is here is speech from before or after it.
    /// `startedAt` finds a recording from before encounter keys existed.
    public func target(in library: [LibraryRecording], startedAt: Date?) -> ImportTarget {
        let matches = library.filter { $0.mediaRelativePath != nil }.recordingsForPendantEncounter(keys: pageKeys, startedAt: startedAt)
        if let first = matches.first { return .existing(first, leftovers: Array(matches.dropFirst())) }
        return library.contains { $0.mediaRelativePath == mediaRelativePath } ? .nothingToDo : .new
    }
}
