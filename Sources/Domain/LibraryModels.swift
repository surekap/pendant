import Foundation

/// The lifecycle of locally derived recording data. No processing implementation
/// is implied by these values.
public enum LibraryProcessingState: String, Codable, CaseIterable, Hashable, Sendable {
    case captured
    case queued
    case processing
    case ready
    case failed
}

/// One point where a recording's audio meets the clock: at `audioOffset` seconds into the audio it was `wallTime`.
/// A pendant recording joins its bursts end to end with no silence, so the clock runs ahead of the audio by the
/// gaps between bursts; one anchor per page keeps a time of day right across a whole day.
public struct ClockAnchor: Codable, Hashable, Sendable {
    public let audioOffset: TimeInterval
    public let wallTime: Date

    public init(audioOffset: TimeInterval, wallTime: Date) {
        self.audioOffset = audioOffset
        self.wallTime = wallTime
    }

    /// True when `new` starts with exactly the pages `old` has: the recording only grew at its end, so a transcript of
    /// the old audio is still right for the first part of the new audio.
    public static func extends(_ old: [ClockAnchor], by new: [ClockAnchor]) -> Bool {
        guard !old.isEmpty, new.count >= old.count else { return false }
        return zip(old, new).allSatisfy { abs($0.audioOffset - $1.audioOffset) < 0.01 && abs($0.wallTime.timeIntervalSince($1.wallTime)) < 1 }
    }
}

public struct LibraryGeneratedArtifact: Identifiable, Codable, Hashable, Sendable {
    /// The kind a summary gets once the user has changed its text.
    public static let editedSummaryKind = "summary · edited by you"
    public var isEditedByUser: Bool { kind == Self.editedSummaryKind }

    public let id: UUID
    public var kind: String
    public var text: String
    public var createdAt: Date

    public init(id: UUID = UUID(), kind: String, text: String, createdAt: Date = Date()) {
        self.id = id
        self.kind = kind
        self.text = text
        self.createdAt = createdAt
    }
}

/// Complete durable metadata for a recording. `mediaRelativePath`, when set,
/// is always relative to the library root and is validated by `LocalLibraryStore`.
public struct LibraryRecording: Identifiable, Codable, Hashable, Sendable {
    public let id: UUID
    public var title: String
    public var source: RecordingSource
    public var mediaRelativePath: String?
    public var startedAt: Date
    public var endedAt: Date?
    public var createdAt: Date
    public var updatedAt: Date
    public var processingState: LibraryProcessingState
    public var notes: String
    public var tags: [String]
    public var transcriptSegments: [TranscriptSegment]
    /// The transcript translated into English, line for line with `transcriptSegments`; empty until translated.
    public var englishSegments: [TranscriptSegment]
    public var generatedArtifacts: [LibraryGeneratedArtifact]
    public var actionItems: [ActionItem]
    /// What was agreed and what was left open, from the latest summary. Kept apart from the summary text so they show as lists.
    public var decisions: [String]
    public var openQuestions: [String]
    /// Transcript lines the user hid (background music, noise): kept in the transcript, left out of the summary, export and preview.
    public var hiddenSegmentIDs: Set<UUID>
    /// Maps audio offsets to the time of day, in order of offset. Empty when unknown: `startedAt + offset` is used then.
    public var clockAnchors: [ClockAnchor]
    /// The transcript is right for the audio from 0 to this many seconds. When the audio grows at the end, only
    /// the rest needs transcribing. Nil: unknown, so the whole audio is transcribed again.
    public var transcribedThrough: TimeInterval?
    /// Left out of transcription on purpose (the rest of a recording after a conversation was cut out of it).
    /// A manual transcription clears it.
    public var skipTranscription: Bool
    /// Real names for diarized labels, e.g. ["Speaker 1": "Anna"], typed by the user, or guessed from a voice print.
    public var speakerNames: [String: String]
    /// Voice print per diarized label (the diarizer's speaker embedding), used to recognise the same person later.
    public var speakerPrints: [String: [Float]]
    /// Labels whose name was guessed from a voice print and not yet confirmed. They never train a voice print.
    public var guessedSpeakerLabels: Set<String>
    /// BCP-47-ish language code whisper reported for this recording (e.g. "sv",
    /// "en"), whether auto-detected or forced. Nil until transcribed.
    public var language: String?
    /// Stable identity of the pendant encounter this recording came from. An encounter
    /// keeps growing across syncs while its audio archive ID changes with every added
    /// page, so this is what lets a later sync update the recording instead of
    /// importing a longer duplicate. Nil for non-pendant recordings and ones imported
    /// before this existed.
    public var pendantEncounterKey: String?
    /// When the audio of a Pendant recording was created or last grew, or when its text last changed after a cut or
    /// a merge. The text export waits until this is 30 minutes old. Nil for a recording from an older library: its
    /// `createdAt` is used then. Edits of text that do not change the audio, such as hiding a line or naming a
    /// speaker, do not change it, so they go out with the next export.
    public var audioChangedAt: Date?
    /// When the labels of the speakers last changed their meaning: after that, "Speaker 1" can be another person. Nil: not
    /// since the first transcript, or not known in an older library.
    public var speakersChangedAt: Date?
    /// What recorded it, for the tag: "Plaud", "Glasses". Only for the source `imported`. It is only shown, and an older app
    /// removes it when it saves the library. Use `deviceName`.
    public var device: String?

    public init(
        id: UUID = UUID(),
        title: String,
        source: RecordingSource,
        mediaRelativePath: String? = nil,
        startedAt: Date = Date(),
        endedAt: Date? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        processingState: LibraryProcessingState = .captured,
        notes: String = "",
        tags: [String] = [],
        transcriptSegments: [TranscriptSegment] = [],
        englishSegments: [TranscriptSegment] = [],
        generatedArtifacts: [LibraryGeneratedArtifact] = [],
        actionItems: [ActionItem] = [],
        decisions: [String] = [],
        openQuestions: [String] = [],
        speakerNames: [String: String] = [:],
        speakerPrints: [String: [Float]] = [:],
        guessedSpeakerLabels: Set<String> = [],
        hiddenSegmentIDs: Set<UUID> = [],
        clockAnchors: [ClockAnchor] = [],
        transcribedThrough: TimeInterval? = nil,
        skipTranscription: Bool = false,
        language: String? = nil,
        pendantEncounterKey: String? = nil,
        audioChangedAt: Date? = nil,
        speakersChangedAt: Date? = nil,
        device: String? = nil
    ) {
        self.id = id
        self.title = title
        self.source = source
        self.mediaRelativePath = mediaRelativePath
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.processingState = processingState
        self.notes = notes
        self.tags = tags
        self.transcriptSegments = transcriptSegments
        self.englishSegments = englishSegments
        self.generatedArtifacts = generatedArtifacts
        self.actionItems = actionItems
        self.decisions = decisions
        self.openQuestions = openQuestions
        self.speakerNames = speakerNames
        self.speakerPrints = speakerPrints
        self.guessedSpeakerLabels = guessedSpeakerLabels
        self.hiddenSegmentIDs = hiddenSegmentIDs
        self.clockAnchors = clockAnchors
        self.transcribedThrough = transcribedThrough
        self.skipTranscription = skipTranscription
        self.language = language
        self.pendantEncounterKey = pendantEncounterKey
        self.audioChangedAt = audioChangedAt
        self.speakersChangedAt = speakersChangedAt
        self.device = device
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, source, mediaRelativePath, startedAt, endedAt, createdAt, updatedAt
        case processingState, notes, tags, transcriptSegments, englishSegments, generatedArtifacts, actionItems, decisions, openQuestions, speakerNames, speakerPrints, guessedSpeakerLabels, hiddenSegmentIDs, clockAnchors, transcribedThrough, skipTranscription, language, pendantEncounterKey, audioChangedAt, speakersChangedAt, device
    }

    /// `actionItems` postdates recordings already saved to disk, so it must be
    /// decoded with `decodeIfPresent` — a plain `decode` would throw
    /// `keyNotFound` on every existing library and, per `LocalLibraryStore`,
    /// take the whole library down with it.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try values.decode(UUID.self, forKey: .id),
            title: try values.decode(String.self, forKey: .title),
            source: try values.decode(RecordingSource.self, forKey: .source),
            mediaRelativePath: try values.decodeIfPresent(String.self, forKey: .mediaRelativePath),
            startedAt: try values.decode(Date.self, forKey: .startedAt),
            endedAt: try values.decodeIfPresent(Date.self, forKey: .endedAt),
            createdAt: try values.decode(Date.self, forKey: .createdAt),
            updatedAt: try values.decode(Date.self, forKey: .updatedAt),
            processingState: try values.decode(LibraryProcessingState.self, forKey: .processingState),
            notes: try values.decode(String.self, forKey: .notes),
            tags: try values.decode([String].self, forKey: .tags),
            transcriptSegments: try values.decode([TranscriptSegment].self, forKey: .transcriptSegments),
            englishSegments: try values.decodeIfPresent([TranscriptSegment].self, forKey: .englishSegments) ?? [],
            generatedArtifacts: try values.decode([LibraryGeneratedArtifact].self, forKey: .generatedArtifacts),
            actionItems: try values.decodeIfPresent([ActionItem].self, forKey: .actionItems) ?? [],
            decisions: try values.decodeIfPresent([String].self, forKey: .decisions) ?? [],
            openQuestions: try values.decodeIfPresent([String].self, forKey: .openQuestions) ?? [],
            speakerNames: try values.decodeIfPresent([String: String].self, forKey: .speakerNames) ?? [:],
            speakerPrints: try values.decodeIfPresent([String: [Float]].self, forKey: .speakerPrints) ?? [:],
            guessedSpeakerLabels: try values.decodeIfPresent(Set<String>.self, forKey: .guessedSpeakerLabels) ?? [],
            hiddenSegmentIDs: try values.decodeIfPresent(Set<UUID>.self, forKey: .hiddenSegmentIDs) ?? [],
            clockAnchors: try values.decodeIfPresent([ClockAnchor].self, forKey: .clockAnchors) ?? [],
            transcribedThrough: try values.decodeIfPresent(TimeInterval.self, forKey: .transcribedThrough),
            skipTranscription: try values.decodeIfPresent(Bool.self, forKey: .skipTranscription) ?? false,
            language: try values.decodeIfPresent(String.self, forKey: .language),
            pendantEncounterKey: try values.decodeIfPresent(String.self, forKey: .pendantEncounterKey),
            audioChangedAt: try values.decodeIfPresent(Date.self, forKey: .audioChangedAt),
            speakersChangedAt: try values.decodeIfPresent(Date.self, forKey: .speakersChangedAt),
            device: try values.decodeIfPresent(String.self, forKey: .device)
        )
    }

    /// The time from the start to the last page with sound; an approximation of audio length, not a decode of the
    /// underlying media file. The Pendant sends pages without sound after the speech, and `endedAt` is the time of the
    /// last page of any kind, so it can be hours later. For a merged pendant encounter the length includes silence
    /// between bursts, so it can run noticeably longer than the actual audio (~37% longer on a measured day of wear).
    public var duration: TimeInterval? {
        guard let endedAt else { return nil }
        // An older end counts: the first part of a recording that was cut keeps the page times of the whole.
        let end = clockAnchors.lazy.map(\.wallTime).max().map { min($0, endedAt) } ?? endedAt
        return max(0, end.timeIntervalSince(startedAt))
    }

    /// The audio of this recording was created or grew, so it must be transcribed again. The text export leaves it out
    /// until `audioChangedAt` is old enough.
    public mutating func markAudioChanged(at date: Date = Date()) {
        audioChangedAt = date
        processingState = .captured
    }

    /// The time of day at `offset` seconds into the audio.
    public func wallClock(atOffset offset: TimeInterval) -> Date {
        guard let anchor = clockAnchors.last(where: { $0.audioOffset <= offset }) ?? clockAnchors.first else {
            return startedAt.addingTimeInterval(offset)
        }
        return anchor.wallTime.addingTimeInterval(offset - anchor.audioOffset)
    }

    /// "14:32:05", or "14:32" without seconds: 24-hour whatever the system's setting, in the user's time zone.
    public func clockText(atOffset offset: TimeInterval, seconds: Bool = true, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.hour, .minute, .second], from: wallClock(atOffset: offset))
        let (h, m, s) = (parts.hour ?? 0, parts.minute ?? 0, parts.second ?? 0)
        return seconds ? String(format: "%02d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", h, m)
    }

    /// The first visible line stamped `stamp` ("14:32", with or without brackets), as the summarizer saw it.
    // ponytail: minute precision, so playback can start up to a minute early.
    public func segmentID(atClock stamp: String?, calendar: Calendar = .current) -> UUID? {
        guard let stamp = stamp?.trimmingCharacters(in: CharacterSet(charactersIn: "[] ")) else { return nil }
        return visibleSegments.first { clockText(atOffset: $0.startTime, seconds: false, calendar: calendar) == stamp }?.id
    }

    /// The transcript without the lines the user hid.
    public var visibleSegments: [TranscriptSegment] { transcriptSegments.filter { !hiddenSegmentIDs.contains($0.id) } }

    /// The name to show for a diarized label: the real name when the summary found one.
    public func speakerName(_ label: String) -> String { speakerNames[label] ?? label }

    /// A voice was told apart and is still called "Speaker N". A name guessed from a voice print counts as a name.
    public var hasUnnamedSpeakers: Bool {
        Set(visibleSegments.compactMap(\.speaker)).contains { speakerNames[$0]?.isEmpty ?? true }
    }

    /// The most recent generated summary, if any.
    public var latestSummary: LibraryGeneratedArtifact? {
        generatedArtifacts.last(where: { $0.kind.hasPrefix("summary") })
    }

    /// The most recent "write cleanly" text, if any.
    public var latestCleanText: LibraryGeneratedArtifact? {
        generatedArtifacts.last(where: { $0.kind.hasPrefix("clean text") })
    }

    /// Summary text when one has been generated, else the opening of the transcript.
    /// Used by list rows to lead with what was said rather than recording metadata.
    public var semanticPreview: String? {
        if let summary = latestSummary {
            return summary.text
        }
        guard !visibleSegments.isEmpty else { return nil }
        return visibleSegments.map(\.text).joined(separator: " ")
    }

    /// True when `title` is still one of the placeholders assigned at import
    /// time (`LibraryController.syncPendant`/`captureTitle`) rather than
    /// something the user typed. Auto-titling from a summary should only ever
    /// replace a placeholder, never a rename.
    public var hasGeneratedTitle: Bool {
        title == "Pendant recording" || title == "Mac audio capture" || title.hasSuffix(" capture")
            || (source == .imported && title == Self.firstTitle(device: deviceName))
    }

    /// `date` is the `updatedAt` of this very version. Writing a date to a file and reading it again can change its last bit.
    public func isVersion(of date: Date) -> Bool { abs(updatedAt.timeIntervalSince(date)) < 0.0001 }

    /// Nothing in it comes from a person: only what the import, the transcription and the automatic summary put there.
    /// When in doubt, false. `generatedTitle` is the title that a summary gave it, and
    /// `firstTitle` the one from the import.
    public func isAsImported(generatedTitle: String?, firstTitle: String = "Pendant recording") -> Bool {
        (title == firstTitle || title == generatedTitle)
            && notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && tags.isEmpty
            && hiddenSegmentIDs.isEmpty && englishSegments.isEmpty && !skipTranscription
            && Set(speakerNames.keys).isSubset(of: guessedSpeakerLabels)
            && generatedArtifacts.allSatisfy { $0.kind.hasPrefix("summary · ") && !$0.isEditedByUser }
            && actionItems.allSatisfy { $0.editedFrom == nil && $0.state == .open && $0.sentToReminders == nil }
    }

    /// Fully transcribed but whisper found no speech — a pendant paging on a
    /// noise blip, not a processing failure. Distinct from `.captured`/`.processing`,
    /// which just haven't run yet.
    public var isEmptyTranscript: Bool {
        processingState == .ready && transcriptSegments.isEmpty
    }
}

/// Drives the Library list's sort menu. A pure function over `LibraryRecording`
/// so it belongs beside the model it sorts, not in the SwiftUI layer.
public enum LibrarySortOrder: String, CaseIterable, Identifiable, Sendable {
    case newest, oldest, longest, shortest, title

    public var id: Self { self }
    public var label: String {
        switch self {
        case .newest: "Newest first"
        case .oldest: "Oldest first"
        case .longest: "Longest first"
        case .shortest: "Shortest first"
        case .title: "Title (A–Z)"
        }
    }
    public var symbol: String {
        switch self {
        case .newest, .oldest: "calendar"
        case .longest, .shortest: "clock"
        case .title: "textformat"
        }
    }

    public func sort(_ recordings: [LibraryRecording]) -> [LibraryRecording] {
        switch self {
        case .newest: recordings.sorted { $0.startedAt > $1.startedAt }
        case .oldest: recordings.sorted { $0.startedAt < $1.startedAt }
        // `duration` is nil for recordings with no `endedAt` yet (still mid-sync).
        // Unknown duration isn't zero duration, so it sorts to the end in both
        // directions rather than coercing to 0 and jumping the "Shortest" queue.
        case .longest:
            recordings.sorted { lhs, rhs in
                switch (lhs.duration, rhs.duration) {
                case let (l?, r?): return l > r
                case (nil, _): return false
                case (_, nil): return true
                }
            }
        case .shortest:
            recordings.sorted { lhs, rhs in
                switch (lhs.duration, rhs.duration) {
                case let (l?, r?): return l < r
                case (nil, _): return false
                case (_, nil): return true
                }
            }
        case .title: recordings.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        }
    }
}

public enum LibrarySearchField: String, Codable, CaseIterable, Hashable, Sendable {
    case title
    case notes
    case tags
    case transcript
    case generatedArtifact
}

public struct LibrarySearchResult: Hashable, Sendable {
    public let recording: LibraryRecording
    public let score: Int
    public let matchedFields: Set<LibrarySearchField>

    public init(recording: LibraryRecording, score: Int, matchedFields: Set<LibrarySearchField>) {
        self.recording = recording
        self.score = score
        self.matchedFields = matchedFields
    }
}

extension Collection where Element == LibraryRecording {
    /// The recording an exported pendant encounter already belongs to, if an earlier
    /// sync imported it. Matches when its stored key is any of the encounter's page `keys`. Recordings imported before keys existed have
    /// none, so those match by an identical start time instead; when several do (the
    /// duplicates this fixes), the longest one wins so it is the one that keeps growing.
    public func recordingForPendantEncounter(keys: Set<String>, startedAt: Date?) -> LibraryRecording? {
        recordingsForPendantEncounter(keys: keys, startedAt: startedAt).first
    }

    /// Every recording that belongs to an encounter. Several can match after a merge that stopped half-way, or with a
    /// longer gap between recordings. The first, the earliest one, carries the encounter on; the others are left over.
    public func recordingsForPendantEncounter(keys: Set<String>, startedAt: Date?) -> [LibraryRecording] {
        let keyed = filter { $0.pendantEncounterKey.map(keys.contains) ?? false }
        if !keyed.isEmpty {
            // The same order at every sync, also for equal start times, so that the first one never changes.
            return keyed.sorted { ($0.startedAt, $0.createdAt, $0.id.uuidString) < ($1.startedAt, $1.createdAt, $1.id.uuidString) }
        }
        guard let startedAt else { return [] }
        return filter { recording in
            guard recording.pendantEncounterKey == nil, case .pendant = recording.source else { return false }
            return recording.startedAt == startedAt
        }.max { ($0.endedAt ?? $0.startedAt) < ($1.endedAt ?? $1.startedAt) }.map { [$0] } ?? []
    }
}
