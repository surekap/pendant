import Foundation

public enum TranscriptStatus: String, Codable, CaseIterable, Sendable {
    case notRequested
    case queued
    case transcribing
    case complete
    case failed
}

public struct TranscriptSegment: Identifiable, Codable, Hashable, Sendable {
    public let id: UUID
    public let startTime: TimeInterval
    public let endTime: TimeInterval
    public var text: String
    public var speaker: String?
    /// The language whisper wrote this line in ("hi"). Nil for a line from an older library: the recording's language is used.
    public var language: String?

    public init(
        id: UUID = UUID(),
        startTime: TimeInterval,
        endTime: TimeInterval,
        text: String,
        speaker: String? = nil,
        language: String? = nil
    ) {
        self.id = id
        self.startTime = max(0, startTime)
        self.endTime = max(max(0, startTime), endTime)
        self.text = text
        self.speaker = speaker
        self.language = language
    }

    private enum CodingKeys: String, CodingKey {
        case id, startTime, endTime, text, speaker, language
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try values.decode(UUID.self, forKey: .id),
            startTime: try values.decode(TimeInterval.self, forKey: .startTime),
            endTime: try values.decode(TimeInterval.self, forKey: .endTime),
            text: try values.decode(String.self, forKey: .text),
            speaker: try values.decodeIfPresent(String.self, forKey: .speaker),
            language: try values.decodeIfPresent(String.self, forKey: .language)
        )
    }

    public var duration: TimeInterval { endTime - startTime }
}

extension Array where Element == TranscriptSegment {
    /// Collapses runs of `minimumRunLength`+ consecutive segments whose text is the
    /// same (ignoring case/whitespace/trailing punctuation) into a single segment
    /// spanning the run. whisper.cpp occasionally locks onto one phrase and repeats
    /// it verbatim for dozens of segments in a row (a decoder hallucination loop,
    /// not real speech) — real repeated phrases in speech don't chain that many
    /// times back-to-back, so a long run is a reliable signal of the bug rather
    /// than content worth keeping duplicated.
    public func collapsingHallucinatedRepeats(minimumRunLength: Int = 3) -> [TranscriptSegment] {
        guard count >= minimumRunLength else { return self }
        var result: [TranscriptSegment] = []
        var runStart = 0
        for i in 1...count {
            let continuesRun = i < count && Self.normalized(self[i].text) == Self.normalized(self[runStart].text)
            if !continuesRun {
                if i - runStart >= minimumRunLength {
                    result.append(TranscriptSegment(startTime: self[runStart].startTime, endTime: self[i - 1].endTime, text: self[runStart].text, speaker: self[runStart].speaker, language: self[runStart].language))
                } else {
                    result.append(contentsOf: self[runStart..<i])
                }
                runStart = i
            }
        }
        return result
    }

    /// Stretches where whisper wrote lines but none survived the clean-up: it got stuck repeating itself, sometimes
    /// until the end of the file, and the speech there was never transcribed. Silence has no lines and is not one.
    /// `self` is whisper's raw output, `cleaned` what was kept of it.
    public func stuckRanges(cleaned: [TranscriptSegment], minimumDuration: TimeInterval = 120) -> [Range<TimeInterval>] {
        guard let first = map(\.startTime).min(), let last = map(\.endTime).max() else { return [] }
        var ranges: [Range<TimeInterval>] = []
        var from = first
        // A collapsed run spans its whole loop, so a kept line only vouches for one whisper window (30 s).
        for line in cleaned.map({ ($0.startTime, Swift.min($0.endTime, $0.startTime + 30)) }) + [(last, last)] {
            let gap = from..<Swift.max(from, line.0)
            if gap.upperBound - from >= minimumDuration, filter({ gap.contains($0.startTime) }).count >= 3 { ranges.append(gap) }
            from = Swift.max(from, line.1)
        }
        return ranges
    }

    private static func normalized(_ text: String) -> String {
        text.trimmingCharacters(in: CharacterSet(charactersIn: ".,!?").union(.whitespacesAndNewlines)).lowercased()
    }

    /// Whisper writes stock text it learned from subtitle files when it hears noise or music: credits ("Textning
    /// Stina Hedin www..."), "Tack till elever och personal ...", "Thanks for watching". Those lines are dropped, and
    /// so is any sentence of four or more words that comes back word for word three or more times (a hallucinated
    /// "Det är en bra." every half minute). Shorter repeats such as "ja precis" are real speech and stay.
    /// ponytail: a hand-kept list; add a pattern when another stock phrase shows up.
    public func droppingKnownHallucinations() -> [TranscriptSegment] {
        func key(_ text: String) -> String {
            text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).joined(separator: " ")
        }
        var counts: [String: Int] = [:]
        for segment in self { counts[key(segment.text), default: 0] += 1 }
        return filter { segment in
            let text = segment.text
            let credit = segment.isStockPhrase
            let words = key(text).split(separator: " ").count
            return !credit && !(words >= 4 && counts[key(text), default: 0] >= 3)
        }
    }

    /// The multilingual whisper model occasionally hallucinates confident text in
    /// the wrong script entirely (Sinhala, CJK, Georgian, ...) on noise/silence,
    /// instead of correctly emitting nothing — a different failure mode than the
    /// repeat-loop `collapsingHallucinatedRepeats` targets. A segment with no letters
    /// in the script of the recording's language is never real output. An unknown
    /// language, or one whose script is not in `scriptRanges`, keeps everything:
    /// losing real text is worse than keeping some noise. Speakers of Indian languages use English words all the time,
    /// and whisper writes some of those in Latin letters, so Latin text is kept there.
    public func droppingWrongScriptGibberish(language: String?) -> [TranscriptSegment] {
        droppingWrongScriptGibberish(languages: language.map { [$0] } ?? [])
    }

    /// The same, for lines that can be in any of these languages.
    public func droppingWrongScriptGibberish(languages: [String]) -> [TranscriptSegment] {
        let known = languages.map(Self.scriptRanges)
        guard !known.isEmpty, !known.contains(nil) else { return self }
        var ranges = known.flatMap { $0 ?? [] }
        if ranges.contains(where: { (0x0900...0x0D7F).contains($0.lowerBound) }) { ranges += Self.latin }
        return filter { $0.text.isEmpty || $0.isWritten(in: ranges) }
    }

    /// The same, for an engine that names one language for a whole recording. The other languages of the user are right too.
    /// When those are not known, every line stays: one in another script can be real speech.
    public func droppingWrongScriptGibberish(heard: String?, spoken: [String]) -> [TranscriptSegment] {
        guard let heard, !spoken.isEmpty else { return self }
        return droppingWrongScriptGibberish(languages: [heard] + spoken)
    }

    /// For an engine that names one language for a whole recording: a line in another script gets the first of the user's
    /// languages that is written in it, and no language when there is none.
    public func labelled(heard: String?, spoken: [String]) -> [TranscriptSegment] {
        map { line in
            var line = line
            line.language = ((heard.map { [$0] } ?? []) + spoken).first { language in Self.scriptRanges(for: language).map(line.isWritten) ?? (language == heard) }
            return line
        }
    }

    private static let latin: [ClosedRange<UInt32>] = [0x41...0x5A, 0x61...0x7A, 0x00C0...0x024F, 0x1E00...0x1EFF] // + Latin Extended Additional (Vietnamese)

    // ponytail: hand-written ranges for the common scripts; add a row when another script's recordings lose text.
    private static func scriptRanges(for language: String) -> [ClosedRange<UInt32>]? {
        let maximal = Locale.Language(identifier: language).maximalIdentifier
        switch Locale.Language(identifier: maximal).script?.identifier {
        case "Latn": return latin
        case "Cyrl": return [0x0400...0x052F] + (language == "sr" ? latin : []) // Serbian is written in both
        case "Grek": return [0x0370...0x03FF, 0x1F00...0x1FFF]
        case "Arab": return [0x0600...0x06FF, 0x0750...0x077F]
        case "Hebr": return [0x0590...0x05FF]
        case "Deva": return [0x0900...0x097F]
        case "Beng": return [0x0980...0x09FF]
        case "Guru": return [0x0A00...0x0A7F]
        case "Gujr": return [0x0A80...0x0AFF]
        case "Taml": return [0x0B80...0x0BFF]
        case "Telu": return [0x0C00...0x0C7F]
        case "Knda": return [0x0C80...0x0CFF]
        case "Mlym": return [0x0D00...0x0D7F]
        case "Thai": return [0x0E00...0x0E7F]
        case "Hans", "Hant": return [0x4E00...0x9FFF]
        case "Jpan": return [0x3040...0x30FF, 0x4E00...0x9FFF]
        case "Kore": return [0x1100...0x11FF, 0x3130...0x318F, 0xAC00...0xD7AF, 0x4E00...0x9FFF]
        default: return nil
        }
    }
}

extension TranscriptSegment {
    /// Text whisper learned from subtitle files and writes when it hears noise or music, in the languages the app offers.
    /// The phrase is the whole line: real sentences start with the same words, and an invented line is better than lost
    /// speech. Only a web address or a credit that ends in a name can vary.
    public var isStockPhrase: Bool { text.range(of: Self.stockPhrases, options: [.regularExpression, .caseInsensitive]) != nil }

    private static let stockPhrases: String = {
        let site = #"(https?://)?www\.[\w.-]+(/\S*)?"#
        // Two to four words with a capital letter. One is not enough: "Captions by Friday." A full stop
        // only follows an initial: "Captions by Friday. Thanks." is two sentences.
        let name = #"(?-i:\p{Lu}(\.|[\p{L}'’-]+)(\s\p{Lu}(\.|[\p{L}'’-]+)){1,3})"#
        let amara = #"amara\.org([ -](community|gemeenschap|gemenskapen))?"#
        let phrases = [
            site, "dimatorzok|authorwave",
            "(textning|undertext(er|ning)?|översättning)( (av|från))?:? (\(name)|\(amara))( \(site))?|tack till elever och personal( (vid|på) (?-i:\\p{Lu})\\w+)?|tack för att ni (har )?tittade",
            "(thanks|thank you) (so much |very much )?for watching( (this|the|my|our) video)?|(subtitles|subtitled|captions) by (\(name)|(the )?\(amara))",
            "sous-titrage (st'? ?\\d+|mfp|fr|soci[ée]t[ée] radio-canada)|sous-titr(age|es|é) (réalisés? )?par (la communauté d['’])?(\(name)|\(amara))|merci d['’]avoir regardé( (cette|la|ma|notre) vidéo)?",
            "untertitel(ung)?( im auftrag)? (des|der|von|vom) (zdf|wdr|ndr|ard|swr|br|funk)( für funk)?(,? \\d{4})?|untertitel(ung)? (der|von|aufgrund der) \(amara)|wdr mediagroup( gmbh)? im auftrag des wdr(,? \\d{4})?|vielen dank fürs? (das )?zuschauen",
            "subtítulos (realizados |creados |hechos )?por (la comunidad de )?(\(name)|\(amara))|gracias por ver (el|este|mi) v[ií]deo",
            "sottotitoli (creati (dalla comunità|da) (\(name)|\(amara))|(e revisione )?a cura di (qtss|\(name)))|grazie per aver guardato( il (mio )?video)?",
            "legendas (pela comunidade( d[aeo])? \(amara)|por \(name))|obrigad[oa] por assistir( (ao|o) v[ií]deo)?",
            "ondertitel(d|ing|s)( door( de)?|:) (\(name)|\(amara))|bedankt voor het kijken",
            "(undertekster|tekste[dt]|teksting) (af|av) (\(name)|\(amara))|(tak|takk) for at (du|i|dere) (så|kiggede)( med)?",
            "tekstitys: \(name)|kiitos katsomisesta|napisy (stworzone|wykonane) przez (społeczność )?(\(name)|\(amara))|dziękuj[ęe]( wam)? za (oglądanie|obejrzenie)( filmu)?",
            "titulky(:| vytvořil) (johnyx|\(name))|děkuj(i|eme) za (sledování|zhlédnutí)( videa)?|ďakujem(e)? za (sledovanie|pozretie)( videa)?",
            "köszönöm,? hogy megnézt(ed|ék|étek)( a videót)?|vă mulțumi(m|esc) pentru vizionare|hvala (vam )?(što pratite( kanal)?|na gledanju)",
            "субтитры (сделал|создавал|подогнал|делал)а? (dimatorzok|\(name))|спасибо за просмотр( видео)?|субтитри (зробив|створив)(ла)? \(name)|дякую за перегляд( відео)?|благодаря за гледането",
            "υπότιτλοι (authorwave|\(name))|altyazı:? m\\.? ?k|altyazı: \(name)|izlediğiniz için teşekkür(ler| ederi[mz])?",
            "देखने के लिए (आपका )?धन्यवाद|பார்த்ததற்கு நன்றி|చూసినందుకు ధన్యవాద(ాలు|ములు)?"
        ]
        // Case folding does not know the Turkish capital letter.
        return #"^\W*("# + phrases.joined(separator: "|").replacingOccurrences(of: "izlediğiniz", with: "[iİ]zlediğiniz") + #")\W*$"#
    }()
}

private extension TranscriptSegment {
    /// A line with only numbers ("2026") belongs to every script.
    func isWritten(in ranges: [ClosedRange<UInt32>]) -> Bool {
        text.unicodeScalars.contains { scalar in ranges.contains { $0.contains(scalar.value) } }
            || (text.contains(where: \.isNumber) && !text.contains(where: \.isLetter))
    }
}

/// One recognized word with its time in the audio, from an engine that reports words rather than segments.
public struct TimedWord: Hashable, Sendable {
    public let word: String
    public let start: TimeInterval
    public let end: TimeInterval

    public init(word: String, start: TimeInterval, end: TimeInterval) {
        self.word = word
        self.start = start
        self.end = end
    }
}

extension TranscriptSegment {
    /// Groups words into lines the way whisper's segments read: a line ends after sentence-ending punctuation,
    /// at a pause longer than `maximumGap`, or at `maximumWords`.
    public static func segments(fromWords words: [TimedWord], maximumGap: TimeInterval = 1, maximumWords: Int = 40) -> [TranscriptSegment] {
        var result: [TranscriptSegment] = []
        var line: [TimedWord] = []
        func flush() {
            guard let first = line.first, let last = line.last else { return }
            result.append(TranscriptSegment(startTime: first.start, endTime: last.end, text: line.map(\.word).joined(separator: " ")))
            line = []
        }
        for word in words {
            if let last = line.last, word.start - last.end > maximumGap { flush() }
            line.append(word)
            if line.count >= maximumWords || word.word.last.map({ ".?!".contains($0) }) == true { flush() }
        }
        flush()
        return result
    }
}

/// A stretch of audio one voice was heard in, as a diarizer reports it. `id` is the diarizer's own label.
public struct SpeakerSpan: Hashable, Sendable {
    public let id: String
    public let start: TimeInterval
    public let end: TimeInterval

    public init(id: String, start: TimeInterval, end: TimeInterval) {
        self.id = id
        self.start = start
        self.end = end
    }
}

extension Array where Element == TranscriptSegment {
    /// Drops long stretches of text that no voice overlaps. On noise, music or silence whisper writes text anyway
    /// ("Tack till elever och personal...", subtitle credits, a phrase repeated every 30 seconds); the speaker
    /// detector is a separate judge of where anyone talks, and finds nobody there. Only a run of consecutive
    /// segments at least `minimumRun` seconds long counts: the detector also misses the odd real "ja" or "mm" in
    /// a conversation, and those short, isolated lines are kept. When this would remove everything, the spans and
    /// the transcript disagree too much to trust, so nothing is removed.
    public func droppingUnvoiced(_ spans: [SpeakerSpan], minimumRun: TimeInterval = 20) -> [TranscriptSegment] {
        func voiced(_ segment: TranscriptSegment) -> Bool {
            spans.contains { Swift.min(segment.endTime, $0.end) - Swift.max(segment.startTime, $0.start) > 0 }
        }
        var kept: [TranscriptSegment] = []
        var run: [TranscriptSegment] = []
        func endRun() {
            if let first = run.first, let last = run.last, last.endTime - first.startTime < minimumRun { kept += run }
            run = []
        }
        for segment in self {
            if voiced(segment) { endRun(); kept.append(segment) } else { run.append(segment) }
        }
        endRun()
        return kept.isEmpty ? self : kept
    }

    /// For a transcript that grew at the end: the lines in `old` keep their labels and only these (new) lines are
    /// labelled, from a diarization of all the audio. A voice the diarizer found in the old part takes the label the
    /// old lines gave it (the label with the most overlap); a voice heard only now gets the next "Speaker N".
    public func assigningSpeakers(_ spans: [SpeakerSpan], keeping old: [TranscriptSegment]) -> [TranscriptSegment] {
        func overlap(_ a: TranscriptSegment, _ b: SpeakerSpan) -> TimeInterval {
            Swift.min(a.endTime, b.end) - Swift.max(a.startTime, b.start)
        }
        var votes: [String: [String: TimeInterval]] = [:]
        for line in old {
            guard let label = line.speaker else { continue }
            for span in spans where overlap(line, span) > 0 { votes[span.id, default: [:]][label, default: 0] += overlap(line, span) }
        }
        var labelOf: [String: String] = votes.compactMapValues { $0.max { $0.value < $1.value }?.key }
        var next = old.compactMap(\.speaker).nextSpeakerNumber
        return old + map { line in
            var best: (id: String, time: TimeInterval)?
            for span in spans where overlap(line, span) > 0 {
                let total = spans.filter { $0.id == span.id }.reduce(0) { $0 + Swift.max(0, overlap(line, $1)) }
                if best == nil || total > best!.time || (total == best!.time && span.id < best!.id) { best = (span.id, total) }
            }
            guard let id = best?.id else { return line }
            if labelOf[id] == nil { labelOf[id] = "Speaker \(next)"; next += 1 }
            var labelled = line
            labelled.speaker = labelOf[id]
            return labelled
        }
    }

    /// Gives each segment the voice that overlaps it most, named "Speaker 1", "Speaker 2", ... in order of first
    /// appearance. A segment no voice overlaps keeps no speaker.
    public func assigningSpeakers(_ spans: [SpeakerSpan]) -> [TranscriptSegment] {
        var labels: [String: String] = [:]
        return map { segment in
            var overlap: [String: TimeInterval] = [:]
            for span in spans {
                let shared = Swift.min(segment.endTime, span.end) - Swift.max(segment.startTime, span.start)
                if shared > 0 { overlap[span.id, default: 0] += shared }
            }
            // Ties go to the alphabetically first id so the result does not depend on dictionary order.
            guard let best = overlap.max(by: { $0.value != $1.value ? $0.value < $1.value : $0.key > $1.key })?.key else { return segment }
            if labels[best] == nil { labels[best] = "Speaker \(labels.count + 1)" }
            var labelled = segment
            labelled.speaker = labels[best]
            return labelled
        }
    }
}

public struct Transcript: Identifiable, Codable, Hashable, Sendable {
    public let id: UUID
    public let recordingID: UUID
    public var engine: String
    public var model: String
    public var language: String?
    public var status: TranscriptStatus
    public var segments: [TranscriptSegment]

    public init(
        id: UUID = UUID(),
        recordingID: UUID,
        engine: String,
        model: String,
        language: String? = nil,
        status: TranscriptStatus,
        segments: [TranscriptSegment] = []
    ) {
        self.id = id
        self.recordingID = recordingID
        self.engine = engine
        self.model = model
        self.language = language
        self.status = status
        self.segments = segments
    }
}
