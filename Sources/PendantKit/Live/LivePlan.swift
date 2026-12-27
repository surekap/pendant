import Foundation

/// One recognizer of Apple, and the languages that it does for the user.
public struct LiveRecognizer: Hashable, Sendable {
    public let locale: String
    public let languages: [String]

    public init(locale: String, languages: [String]) { (self.locale, self.languages) = (locale, languages) }
}

/// The recognizers for the languages that a person speaks (`SpokenLanguages`).
public enum LivePlan {
    /// macOS lets an app use so many languages.
    static let most = 5
    /// Apple has one model for all of these. It also writes English, and follows a change inside a sentence.
    private static let indian: Set = ["hi", "ta", "te", "kn", "ml", "mr", "gu", "bn", "pa", "ur", "ne"]
    private static let others = ["fr": "fr-FR", "de": "de-DE", "es": "es-ES", "it": "it-IT", "pt": "pt-BR"]

    /// Empty when Apple offers none of the languages. `offered` has the recognizers of this macOS (nil: all). The shared
    /// Indian model came after macOS 26: without it, each language gets its own.
    public static func recognizers(for spoken: [String], offered: Set<String>? = nil) -> [LiveRecognizer] {
        let spoken = spoken.isEmpty ? ["en"] : spoken
        let shared = spoken.filter { $0 == "en" || indian.contains($0) }
        var plan = spoken.compactMap { language in others[language].map { LiveRecognizer(locale: $0, languages: [language]) } }
        if shared == ["en"] || offered?.contains("mul-IN") == false {
            plan.insert(contentsOf: shared.map { LiveRecognizer(locale: "\($0)-IN", languages: [$0]) }, at: 0)
        } else if !shared.isEmpty {
            plan.insert(LiveRecognizer(locale: "mul-IN", languages: shared), at: 0)
        }
        return Array(plan.filter { offered?.contains($0.locale) ?? true }.prefix(most))
    }

    public static func onlyInTheFinalTranscript(_ spoken: [String], offered: Set<String>? = nil) -> [String] {
        let heard = Set(recognizers(for: spoken, offered: offered).flatMap(\.languages))
        return spoken.filter { !heard.contains($0) }
    }
}
