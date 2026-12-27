/// The fields a person edits on a recording's page: title, tags (without the Private mark, which has a switch) and notes. Everything else
/// (transcript, summary, tasks) is produced by the app and can change underneath an edit.
public struct RecordingEdits: Equatable, Sendable {
    public var title: String
    public var tags: [String]
    public var notes: String

    public init(_ recording: LibraryRecording) {
        title = recording.title
        tags = recording.visibleTags
        notes = recording.notes
    }

    /// `updated` with only the fields changed since `baseline` laid over it. A title the
    /// summary generated meanwhile survives an edit to the notes, and an edit survives
    /// a reload that carries a new transcript.
    public func applied(to updated: LibraryRecording, since baseline: RecordingEdits) -> LibraryRecording {
        var merged = updated
        if title != baseline.title { merged.title = title }
        if tags != baseline.tags { merged.setTags(tags) }
        if notes != baseline.notes { merged.notes = notes }
        return merged
    }
}
