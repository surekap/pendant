import Domain
import Foundation

/// What the owner can allow another app to read.
public enum GatewayScope: String, Codable, CaseIterable, Sendable {
    case items = "items.read", transcripts = "transcripts.read", summaries = "summaries.read", notes = "notes.read", media = "media.read", devices = "devices.read"
}

/// A field that is always there, and `null` when it is empty. A field that is not there has another meaning.
@propertyWrapper
struct Nullable<Value: Encodable & Equatable & Sendable>: Encodable, Equatable, Sendable {
    var wrappedValue: Value?

    init(wrappedValue: Value?) { self.wrappedValue = wrappedValue }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        if let wrappedValue { try container.encode(wrappedValue) } else { try container.encodeNil() }
    }
}

/// One recording in contract v2 (docs/GATEWAY.md). `make` is a pure function of its inputs.
struct GatewayItem: Equatable, Sendable {
    struct Source: Encodable, Equatable, Sendable {
        let kind: String
        @Nullable var deviceId: String?
        let name: String
    }

    struct Speaker: Encodable, Equatable, Sendable {
        let label: String
        @Nullable var personId: String?
        @Nullable var name: String?
        /// `confirmed`, `guessed` or `none`.
        let attribution: String
        let isOwner: Bool
    }

    struct Line: Encodable, Equatable, Sendable {
        let id: UUID
        let start, end: Date
        let audioOffset: TimeInterval
        @Nullable var language: String?
        let text: String
        @Nullable var speaker: Speaker?
    }

    struct Task: Encodable, Equatable, Sendable {
        let id: UUID
        let text: String
        @Nullable var owner: String?
        let done: Bool
    }

    struct Summary: Encodable, Equatable, Sendable {
        /// Nil when there are tasks only.
        @Nullable var text: String?
        let editedByUser: Bool
        @Nullable var createdAt: Date?
        let decisions, openQuestions: [String]
        let tasks: [Task]
    }

    enum State: String, Encodable, Sendable { case processing, ready, failed }

    let id: UUID
    let state: State
    let source: Source
    let startedAt: Date
    let endedAt: Date?
    let title: String
    let tags, languages: [String]
    let mergedFrom: [UUID]
    /// Nil while the text is not ready, or changes now.
    let lines: [Line]?
    let summary: Summary?
    let notes: String?
    let hasAudio: Bool
    /// Changes only with the text, the times and the speakers.
    let textHash: String?
    /// Changes with everything that a client could see.
    private(set) var digest = ""

    /// The Pendant can still add audio until this time.
    static func settles(_ recording: LibraryRecording) -> Date { (recording.audioChangedAt ?? recording.createdAt).addingTimeInterval(LibraryExport.settleTime) }

    static func make(_ recording: LibraryRecording, owner: OwnerProfile, mergedFrom: [UUID], pendantDeviceID: String?, macDeviceID: String, now: Date) -> GatewayItem {
        let state: State = switch recording.processingState {
        case .failed: .failed
        case .ready where now >= settles(recording): .ready
        default: .processing
        }
        let lines = state == .ready ? lines(of: recording, owner: owner) : nil
        let notes = recording.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        var item = GatewayItem(
            id: recording.id, state: state, source: source(of: recording, pendant: pendantDeviceID, mac: macDeviceID),
            startedAt: recording.startedAt, endedAt: end(of: recording), title: recording.title, tags: recording.visibleTags, languages: recording.languages,
            mergedFrom: mergedFrom.sorted { $0.uuidString < $1.uuidString }, lines: lines, summary: summary(of: recording), notes: notes.isEmpty ? nil : notes,
            hasAudio: recording.mediaRelativePath != nil,
            textHash: lines.flatMap { try? encoder.encode($0) }.map { "sha256:" + PendantPageLedger.sha256Hex($0) })
        item.digest = (try? item.json(scopes: Set(GatewayScope.allCases), revision: 0, changedAt: .distantPast)).map(PendantPageLedger.sha256Hex) ?? ""
        return item
    }

    private static func source(of recording: LibraryRecording, pendant: String?, mac: String) -> Source {
        switch recording.source {
        case .pendant(let name): Source(kind: "pendant", deviceId: pendant, name: name.isEmpty ? "Pendant" : name)
        case .macApplication(let name): Source(kind: "mac", deviceId: mac, name: name)
        case .systemAudio: Source(kind: "mac", deviceId: mac, name: "System Audio")
        case .imported: Source(kind: "imported", deviceId: nil, name: recording.deviceName)
        }
    }

    /// The end of the last sound or of the last line. `endedAt` of a Pendant recording is the time of its last page of any
    /// kind, which can be hours later.
    private static func end(of recording: LibraryRecording) -> Date? {
        let line = recording.transcriptSegments.map(\.endTime).max()
        guard let page = recording.clockAnchors.last else { return [recording.endedAt, line.map(recording.wallClock)].compactMap { $0 }.max() }
        return recording.wallClock(atOffset: max(page.audioOffset, recording.transcribedThrough ?? 0, line ?? 0))
    }

    private static func lines(of recording: LibraryRecording, owner: OwnerProfile) -> [Line] {
        recording.visibleSegments.enumerated().sorted { ($0.element.startTime, $0.offset) < ($1.element.startTime, $1.offset) }.compactMap { _, segment in
            let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            let speaker = segment.speaker.map { label in
                let given = recording.speakerNames[label]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "", name = given.isEmpty ? nil : given
                return Speaker(label: label, personId: nil, name: name,
                               attribution: name == nil ? "none" : recording.guessedSpeakerLabels.contains(label) ? "guessed" : "confirmed",
                               isOwner: name.map(owner.isOwner) ?? false)
            }
            let start = recording.wallClock(atOffset: segment.startTime)
            return Line(id: segment.id, start: start, end: start.addingTimeInterval(segment.endTime - segment.startTime), audioOffset: segment.startTime,
                        language: segment.language ?? recording.language, text: text, speaker: speaker)
        }
    }

    private static func summary(of recording: LibraryRecording) -> Summary? {
        let latest = recording.latestSummary
        guard latest != nil || !(recording.decisions.isEmpty && recording.openQuestions.isEmpty && recording.actionItems.isEmpty) else { return nil }
        return Summary(text: latest?.text, editedByUser: latest?.isEditedByUser ?? false, createdAt: latest?.createdAt, decisions: recording.decisions,
                       openQuestions: recording.openQuestions,
                       tasks: recording.actionItems.map { Task(id: $0.id, text: $0.text, owner: $0.owner, done: $0.state == .completed) })
    }

    static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    private struct Transcript: Encodable {
        let hash: String?
        @Nullable var producer: String?
        let lines: [Line]
    }

    private struct Audio: Encodable { let available: Bool }

    /// Optional parts of this are not there when they are nil.
    private struct Document: Encodable {
        let schema = 2
        let id: UUID
        let revision: Int64
        let changedAt: Date
        let state: State
        let source: Source
        let startedAt: Date
        @Nullable var endedAt: Date?
        @Nullable var clockUncertaintySeconds: Double?
        let title: String
        let tags, languages: [String]
        let mergedFrom: [UUID]
        let transcript: Transcript?
        let summary: Nullable<Summary>?
        let notes: Nullable<String>?
        let audio: Audio?
    }

    /// Only the parts that the scopes allow.
    func json(scopes: Set<GatewayScope>, revision: Int64, changedAt: Date) throws -> Data {
        try Self.encoder.encode(Document(
            id: id, revision: revision, changedAt: changedAt, state: state, source: source, startedAt: startedAt, endedAt: endedAt, clockUncertaintySeconds: nil,
            title: title, tags: tags, languages: languages, mergedFrom: mergedFrom,
            transcript: scopes.contains(.transcripts) ? lines.map { Transcript(hash: textHash, producer: nil, lines: $0) } : nil,
            summary: scopes.contains(.summaries) && state == .ready ? Nullable(wrappedValue: summary) : nil,
            notes: scopes.contains(.notes) ? Nullable(wrappedValue: notes) : nil,
            audio: scopes.contains(.media) ? Audio(available: hasAudio) : nil))
    }
}
