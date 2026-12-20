import Foundation

/// A transcript with everything the user, or a voice print, has marked on it: hidden lines, and names, voice prints and
/// unconfirmed names for each speaker label. A cut, a merge and a new transcription change all of it together, so that
/// no mark is lost and no name moves to another person.
public struct MarkedTranscript: Equatable, Sendable {
    public var lines: [TranscriptSegment]
    public var hidden: Set<UUID>
    public var names: [String: String]
    public var prints: [String: [Float]]
    public var guessed: Set<String>

    public init(lines: [TranscriptSegment] = [], hidden: Set<UUID> = [], names: [String: String] = [:],
                prints: [String: [Float]] = [:], guessed: Set<String> = []) {
        self.lines = lines
        self.hidden = hidden
        self.names = names
        self.prints = prints
        self.guessed = guessed
    }

    /// Only the marks that belong to a line that is here. A name whose lines are gone must not wait for the next voice
    /// that gets the same label.
    public var withoutUnusedMarks: MarkedTranscript {
        let ids = Set(lines.map(\.id)), labels = Set(lines.compactMap(\.speaker))
        return MarkedTranscript(lines: lines, hidden: hidden.intersection(ids), names: names.filter { labels.contains($0.key) },
                                prints: prints.filter { labels.contains($0.key) }, guessed: guessed.intersection(labels))
    }

    /// The pieces after cuts: each has its lines and their marks. `deleted` is the piece that is deleted next.
    public func cut(at cuts: [TranscriptCut], deleting deleted: Int? = nil) -> [MarkedTranscript] {
        lines.cut(at: cuts, deleting: deleted).map { piece in
            var marked = self
            marked.lines = piece
            return marked.withoutUnusedMarks
        }
    }

    /// Several transcripts one after another, each moved to where its audio starts. "Speaker 1" of one recording is not
    /// "Speaker 1" of another: every later recording gets labels of its own, so a name stays with the voice it was given to.
    public static func joined(_ parts: [(transcript: MarkedTranscript, offset: TimeInterval)]) -> MarkedTranscript {
        var result = MarkedTranscript()
        var next = 1
        for (index, part) in parts.enumerated() {
            let part = (transcript: part.transcript.withoutUnusedMarks, offset: part.offset)
            var label: [String: String] = [:]
            for old in part.transcript.lines.compactMap(\.speaker) where label[old] == nil {
                if index == 0 { label[old] = old } else { label[old] = "Speaker \(next)"; next += 1 }
            }
            if index == 0 { next = label.keys.nextSpeakerNumber }
            result.lines += part.transcript.lines.shifted(by: part.offset).map { line in
                var line = line
                line.speaker = line.speaker.flatMap { label[$0] }
                return line
            }
            result.hidden.formUnion(part.transcript.hidden)
            for (old, new) in label {
                result.names[new] = part.transcript.names[old]
                result.prints[new] = part.transcript.prints[old]
                if part.transcript.guessed.contains(old) { result.guessed.insert(new) }
            }
        }
        return result
    }

    /// The audio grew: `new` replaces the lines that begin at `start` or later. The others stay as they are now, with the
    /// marks the user made while the transcription ran. `spans` are the voices in all of the audio, if they are known.
    public func adding(_ new: [TranscriptSegment], from start: TimeInterval, spans: [SpeakerSpan]?) -> MarkedTranscript {
        var result = self
        result.lines = lines.filter { $0.startTime < start }
        result = result.withoutUnusedMarks
        if let spans, !spans.isEmpty {
            result.lines = new.assigningSpeakers(spans, keeping: result.lines)
        } else {
            result.lines += new
        }
        result.hidden.formUnion(hiddenAgain(in: new))
        return result
    }

    /// All of the audio was transcribed again, though the user did not ask for it. What was hidden stays hidden, and a
    /// name the user confirmed stays with the voice that sounds the same. `newPrints` are the prints of the new labels.
    public func replaced(by new: [TranscriptSegment], prints newPrints: [String: [Float]]) -> MarkedTranscript {
        let confirmed = VoicePrints.people(in: [self])
        return MarkedTranscript(lines: new, hidden: hiddenAgain(in: new),
                                names: VoicePrints.guessNames(prints: newPrints, people: confirmed), prints: newPrints)
    }

    /// Adds the prints of labels that have none, and a guessed name for each label without a name.
    public mutating func recognise(prints found: [String: [Float]], people: [String: [Float]]) {
        prints.merge(found) { old, _ in old }
        let unnamed = found.filter { names[$0.key]?.isEmpty ?? true }
        for (label, name) in VoicePrints.guessNames(prints: unnamed, people: people) {
            names[label] = name
            guessed.insert(label)
        }
    }

    /// The new lines that lie for more than half in time that is hidden now.
    private func hiddenAgain(in new: [TranscriptSegment]) -> Set<UUID> {
        let old = lines.filter { hidden.contains($0.id) }.sorted { $0.startTime < $1.startTime }
        guard !old.isEmpty else { return [] }
        return Set(new.filter { line in
            var covered: TimeInterval = 0, through = line.startTime
            for range in old where range.endTime > through && range.startTime < line.endTime {
                covered += min(line.endTime, range.endTime) - max(through, range.startTime)
                through = min(line.endTime, range.endTime)
            }
            return covered > 0 && covered > (line.endTime - line.startTime) / 2
        }.map(\.id))
    }
}

public extension Array where Element == TranscriptSegment {
    /// Where to start transcribing audio that grew, when these lines are the transcript of its first `through` seconds.
    /// A little before its end, so that a sentence cut in two is written whole. A line that crosses that moment stays,
    /// with what the user changed in it, and the new part starts where it ends: no words are lost or written twice.
    func tailStart(after through: TimeInterval) -> TimeInterval {
        var start = Swift.max(0, through - 10)
        while let crossing = first(where: { $0.startTime < start && $0.endTime > start }) { start = crossing.endTime }
        // A line up to the very end can stop in the middle of a word. The last second is heard again: a word twice is
        // better than half a word.
        return start > through - 1 ? Swift.max(0, through - 1) : start
    }
}

extension Collection where Element == String {
    /// The number for the next "Speaker N" that none of these labels has.
    var nextSpeakerNumber: Int { (compactMap { Int($0.replacingOccurrences(of: "Speaker ", with: "")) }.max() ?? 0) + 1 }
}

public extension LibraryRecording {
    /// The transcript with its marks, to read and change as one. Every line says its language here, also a line from an
    /// older library, so that it keeps it when the line moves to another recording or other languages are added.
    var marked: MarkedTranscript {
        get {
            MarkedTranscript(lines: transcriptSegments.map { line in
                var line = line
                line.language = line.language ?? language
                return line
            }, hidden: hiddenSegmentIDs, names: speakerNames, prints: speakerPrints, guessed: guessedSpeakerLabels)
        }
        set {
            transcriptSegments = newValue.lines
            hiddenSegmentIDs = newValue.hidden
            speakerNames = newValue.names
            speakerPrints = newValue.prints
            guessedSpeakerLabels = newValue.guessed
        }
    }
}

public extension ClockAnchor {
    /// Moves lines to where the same moment is in new audio, after pages were added before or between the old ones.
    /// Audio that only got longer or shorter at its end moves nothing.
    static func move(_ lines: [TranscriptSegment], from old: [ClockAnchor], to new: [ClockAnchor]) -> [TranscriptSegment] {
        guard !old.isEmpty, !new.isEmpty, !extends(old, by: new), !extends(new, by: old) else { return lines }
        func moved(_ offset: TimeInterval) -> TimeInterval {
            let from = old.last { $0.audioOffset <= offset + 0.001 } ?? old[0]
            let into = offset - from.audioOffset
            // The same page, if the new audio has it; otherwise the last one before that moment.
            if let same = new.first(where: { abs($0.wallTime.timeIntervalSince(from.wallTime)) < 0.001 }) { return same.audioOffset + into }
            let time = from.wallTime.addingTimeInterval(into)
            guard let index = new.lastIndex(where: { $0.wallTime <= time }) else { return 0 }
            let place = new[index].audioOffset + time.timeIntervalSince(new[index].wallTime)
            return index + 1 < new.count ? min(place, new[index + 1].audioOffset) : place
        }
        return lines.map {
            let start = moved($0.startTime)
            return TranscriptSegment(id: $0.id, startTime: start, endTime: max(start, moved($0.endTime)), text: $0.text, speaker: $0.speaker, language: $0.language)
        }
    }
}
