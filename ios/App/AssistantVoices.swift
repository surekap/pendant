import AVFoundation
import ChinwaggleUI
import SwiftUI

/// The voices of Apple on this iPhone. Apps cannot use the voices of Siri, and an app cannot download a voice.
enum AssistantVoices {
    struct Voice: Identifiable, Equatable {
        /// `better`: "Enhanced" in the settings of iOS.
        enum Quality: Int, Comparable {
            case normal, better, best
            static func < (one: Self, other: Self) -> Bool { one.rawValue < other.rawValue }
        }
        let id: String, name: String, language: String, quality: Quality
        /// "en" of "en-IN".
        var base: String { String(language.prefix { $0 != "-" && $0 != "_" }) }
        var details: String {
            let place = Locale.current.localizedString(forIdentifier: language) ?? language
            return quality == .best ? "\(place), Premium" : quality == .better ? "\(place), Enhanced" : place
        }
    }

    static func installed() -> [Voice] {
        // The two old families of voices sound like a machine.
        AVSpeechSynthesisVoice.speechVoices().filter { one in
            one.voiceTraits.isDisjoint(with: [.isNoveltyVoice, .isPersonalVoice]) && !["com.apple.eloquence.", "com.apple.speech.synthesis.voice."].contains(where: one.identifier.hasPrefix)
        }.map {
            Voice(id: $0.identifier, name: $0.name, language: $0.language, quality: $0.quality == .premium ? .best : $0.quality == .enhanced ? .better : .normal)
        }
    }

    /// The choice of the person, or else the best one. Nil when only normal ones are there: then iOS knows better which one the person uses.
    /// `regions`: the languages of the iPhone, such as "en-IN". A voice of the person's own region goes before one of the same quality.
    static func pick(_ language: String, of voices: [Voice], chosen: String?, regions: [String]) -> Voice? {
        let same = voices.filter { $0.base == language }
        if let chosen, let one = same.first(where: { $0.id == chosen }) { return one }
        func place(_ voice: Voice) -> Int { regions.firstIndex(of: voice.language) ?? regions.count }
        return same.filter { $0.quality > .normal }.min { ($1.quality.rawValue, place($0), $0.id) < ($0.quality.rawValue, place($1), $1.id) }
    }

    /// Languages of the person, without the region. English is always there: the answers can be English.
    static var languages: [String] {
        (Locale.preferredLanguages + ["en"]).map { String($0.prefix { $0 != "-" }) }.reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
    }

    static func sample(_ language: String) -> String {
        switch language {
        case "hi": "नमस्ते। आपके सवालों के जवाब इस आवाज़ में आएँगे।"
        case "te": "నమస్కారం. మీ ప్రశ్నలకు సమాధానాలు ఈ స్వరంలో వస్తాయి."
        case "sv": "Hej. Så här låter svaren på dina frågor."
        default: "Hello. This is how the answers to your questions sound."
        }
    }
}

/// A choice for each language, with a sample.
struct AssistantVoicesView: View {
    @ObservedObject var assistant: Assistant
    @Environment(\.scenePhase) private var phase
    @State private var voices: [AssistantVoices.Voice] = []

    var body: some View {
        LookForm {
            if let trouble = assistant.trouble, case .text(let text) = trouble { Problem(text: text) }
            ForEach(AssistantVoices.languages, id: \.self) { language in
                let some = voices.filter { $0.base == language }.sorted { ($1.quality.rawValue, $0.name, $0.language) < ($0.quality.rawValue, $1.name, $1.language) }
                Section(Locale.current.localizedString(forLanguageCode: language) ?? language) {
                    let best = AssistantVoices.pick(language, of: voices, chosen: nil, regions: Locale.preferredLanguages)
                    row("Best on this iPhone", best.map { "\($0.name), \($0.details)" } ?? "The voice of iOS", isOn: chosen(language) == nil) { choose(nil, language, sample: best?.id) }
                    ForEach(some) { voice in row(voice.name, voice.details, isOn: chosen(language) == voice.id) { choose(voice.id, language, sample: voice.id) } }
                }
            }
            Section("Get a better voice") {
                Text("The voices with Premium or Enhanced sound more natural. iOS downloads them, not this app:")
                Text("1. Open the Settings app of the iPhone.\n2. Tap Accessibility, then Read & Speak (on some iPhones: Spoken Content), then Voices.\n3. Choose the language, and then a voice.\n4. Tap the download button next to Premium or Enhanced.\n5. Come back here. The new voice is in the list.")
                Text("Apps cannot use the voices of Siri.").foregroundStyle(Color.lookSoftInk)
            }
        }
        .navigationTitle("Voice")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: phase, initial: true) { if phase == .active { voices = AssistantVoices.installed() } }
        .onDisappear { if !assistant.isBusy { assistant.stopSpeaking() } }
    }

    /// A voice that was removed in iOS is no choice any more.
    private func chosen(_ language: String) -> String? { assistant.settings.voices?[language].flatMap { id in voices.contains { $0.id == id } ? id : nil } }

    private func choose(_ id: String?, _ language: String, sample: String?) {
        var all = assistant.settings.voices ?? [:]
        all[language] = id
        assistant.settings.voices = all
        assistant.trySample(sample, AssistantVoices.sample(language))
    }

    private func row(_ name: String, _ details: String, isOn: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                VStack(alignment: .leading) {
                    Text(name).foregroundStyle(Color.lookInk)
                    Text(details).font(.footnote).foregroundStyle(Color.lookSoftInk)
                }
                Spacer()
                if isOn { Image(systemName: "checkmark").foregroundStyle(Color.lookPrimary) }
            }
        }
        .accessibilityHint("Plays a sample").accessibilityAddTraits(isOn ? .isSelected : [])
    }
}
