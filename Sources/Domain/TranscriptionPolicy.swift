import Foundation

/// What to do with a finished transcription, and which recording the queue takes next. Pure, so the app can
/// be correct about audio that grows while it is being transcribed without a test that needs whisper.
public enum TranscriptionPolicy {
    public enum Decision: Equatable, Sendable {
        /// The audio is still the one that was transcribed: save the transcript, the recording is ready.
        case save
        /// The audio grew at its end meanwhile: save the transcript of the part that was done, and leave the
        /// recording queued so the next pass transcribes only the new part.
        case saveAndTranscribeRest
        /// The audio changed in another way: the transcript does not fit it. Drop it and start over.
        case discard
    }

    /// `started…` is the recording as it was when the transcription began; `latest…` as it is when the result is saved.
    public static func decide(
        startedPath: String?, startedAnchors: [ClockAnchor], latestPath: String?, latestAnchors: [ClockAnchor]
    ) -> Decision {
        if startedPath == latestPath { return .save }
        return ClockAnchor.extends(startedAnchors, by: latestAnchors) ? .saveAndTranscribeRest : .discard
    }

    /// A failure marks the recording failed only when its audio is still the one that failed. New audio has not
    /// been tried yet, so it stays in the queue.
    public static func stateAfterFailure(startedPath: String?, latestPath: String?) -> LibraryProcessingState {
        startedPath == latestPath ? .failed : .captured
    }

    /// One try at one audio file. A recording whose audio changed may be tried again.
    public struct Attempt: Hashable, Sendable {
        public let id: UUID
        public let path: String?
        public init(_ recording: LibraryRecording) {
            id = recording.id
            path = recording.mediaRelativePath
        }
    }

    /// Shared by the automatic queue and the manual bulk action.
    public static func eligible(_ row: LibraryRecording, allowingPrivate: Bool, hiddenIDs: Set<UUID> = []) -> Bool {
        row.mediaRelativePath != nil && !row.skipTranscription
            && (allowingPrivate || (!row.isPrivate && !hiddenIDs.contains(row.id)))
    }

    /// The next recording to transcribe in one run of the queue: the one that started last, so that a new recording does
    /// not wait for an old backlog. With equal times, the first in the list. It skips what this run already tried.
    /// Without that, a recording that cannot be saved would be picked again for ever.
    public static func next(
        in recordings: [LibraryRecording], tried: Set<Attempt>, allowingPrivate: Bool = true, hiddenIDs: Set<UUID> = []
    ) -> LibraryRecording? {
        var newest: LibraryRecording?
        for recording in recordings where recording.processingState == .captured && !tried.contains(Attempt(recording)) {
            guard eligible(recording, allowingPrivate: allowingPrivate, hiddenIDs: hiddenIDs) else { continue }
            if let found = newest, recording.startedAt <= found.startedAt { continue }
            newest = recording
        }
        return newest
    }
}
