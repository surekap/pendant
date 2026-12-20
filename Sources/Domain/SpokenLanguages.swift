import Foundation

/// The languages a person speaks, for a recording with several of them. A language is the code whisper uses ("hi").
public enum SpokenLanguages {
    /// What Settings offers: English, the Indian languages that whisper knows, then the main European ones.
    public static let choices = [
        "en",
        "hi", "ta", "te", "kn", "ml", "mr", "gu", "bn", "pa", "ur", "as", "ne", "sa", "sd",
        "fr", "de", "es", "it", "pt", "nl", "sv", "no", "da", "fi", "is", "pl", "cs", "sk", "hu", "ro", "bg", "el",
        "hr", "sr", "sl", "uk", "ru", "lt", "lv", "et", "ca", "tr"
    ]

    /// What was saved, without codes that are not offered. Nothing saved, or nothing usable, gives the languages set on
    /// the Mac (`Locale.preferredLanguages`). Empty means "not chosen", and whisper's own answer is used: with a language of
    /// the Mac that is not offered (Japanese), the others alone would force that speech into one of them.
    public static func valid(_ saved: [String]?, mac: [String]) -> [String] {
        let kept = choices.filter { (saved ?? []).contains($0) }
        guard kept.isEmpty else { return kept }
        let own = mac.map { identifier -> String in
            let code = Locale.Language(identifier: identifier).languageCode?.identifier ?? identifier
            return ["nb", "nn"].contains(code) ? "no" : code // whisper has one code for Norwegian
        }
        return own.allSatisfy(choices.contains) ? choices.filter(own.contains) : []
    }

    /// `chosen` with `code` switched on or off, in the order of `choices`. The last language cannot be switched off.
    public static func setting(_ code: String, _ isOn: Bool, in chosen: [String]) -> [String] {
        let next = choices.filter { $0 == code ? isOn : chosen.contains($0) }
        return next.isEmpty ? chosen : next
    }

    /// "Hindi" for "hi", in English whatever the language of the Mac. A code without a name stays as it is.
    public static func name(_ code: String) -> String {
        Locale(identifier: "en").localizedString(forLanguageCode: code) ?? code
    }

    /// "Hindi, English and Tamil".
    public static func list(_ codes: [String]) -> String {
        let names = codes.map(name)
        guard let last = names.last, names.count > 1 else { return names.first ?? "" }
        return names.dropLast().joined(separator: ", ") + " and " + last
    }

    /// What a prompt says about the language of the transcript: nil when it is not known. The language with the most
    /// speech comes first in `codes`.
    public static func prompt(_ codes: [String]) -> String? {
        guard let main = codes.first else { return nil }
        guard codes.count > 1 else { return "The transcript is in \(name(main))." }
        return "The transcript is in several languages: \(list(codes)). Most of it is in \(name(main))."
    }
}

public extension Array where Element == TranscriptSegment {
    /// Every language of these lines, the one with the most speech first. `fallback` is the language of a line that has
    /// none of its own: a line from a library made before lines had a language.
    func languages(fallback: String?) -> [String] {
        var order: [String] = [], seconds: [String: TimeInterval] = [:]
        for line in self {
            guard let language = line.language ?? fallback else { continue }
            if seconds[language] == nil { order.append(language) }
            seconds[language, default: 0] += line.duration
        }
        return order.enumerated().sorted { (-seconds[$0.element]!, $0.offset) < (-seconds[$1.element]!, $1.offset) }.map(\.element)
    }
}

public extension LibraryRecording {
    /// Every language of the lines that are not hidden, the one with the most speech first.
    var languages: [String] { languages(of: visibleSegments) }

    /// Every language of `lines`, which are lines of this recording. Without lines, the language of the recording.
    func languages(of lines: [TranscriptSegment]) -> [String] {
        let found = lines.languages(fallback: language)
        return found.isEmpty ? language.map { [$0] } ?? [] : found
    }

    /// A translation to English has something to do: a line is not English, or its language is not known.
    var hasLinesToTranslate: Bool { transcriptSegments.contains { ($0.language ?? language) != "en" } }

    /// Each label of the old lines still has a line of its own there, and no line got another label.
    private static func keepsSpeakers(_ old: [TranscriptSegment], in new: [TranscriptSegment]) -> Bool {
        let now = Dictionary(new.map { ($0.id, $0.speaker) }, uniquingKeysWith: { $1 })
        var kept: Set<String> = []
        for line in old {
            guard let speaker = line.speaker, let found = now[line.id] else { continue }
            guard found == speaker else { return false }
            kept.insert(speaker)
        }
        return Set(old.compactMap(\.speaker)).isSubset(of: kept)
    }

    /// Replaces the transcript. `heard` is the language of the recording for lines that have none of their own.
    /// `language` becomes the one with the most speech.
    mutating func setTranscript(_ transcript: MarkedTranscript, heard: String?) {
        let old = transcriptSegments
        marked = transcript
        if !Self.keepsSpeakers(old, in: transcriptSegments) { speakersChangedAt = Date() }
        language = heard ?? language
        language = transcriptSegments.languages(fallback: language).first ?? language
    }
}
