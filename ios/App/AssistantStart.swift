import AppIntents

/// "Ask a Question": for the Action button, Siri and the Shortcuts app. It opens the app, and the app listens.
/// The question is still spoken in the app, and an action still needs a tap there.
struct AskIntent: AppIntent {
    static let title: LocalizedStringResource = "Ask a Question"
    static let description = IntentDescription("Opens the app and listens to your question for ChatGPT or Claude.")
    static let supportedModes: IntentModes = .foreground(.immediate)

    @MainActor func perform() async throws -> some IntentResult {
        AssistantStart.shared.ask()
        return .result()
    }
}

struct AssistantShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: AskIntent(), phrases: ["Ask \(.applicationName)", "Ask \(.applicationName) a question"], shortTitle: "Ask a Question", systemImageName: "bubble.left.and.text.bubble.right")
    }
}

/// A start from outside the app. The main screen opens the page of the assistant, and only that page takes the start:
/// the microphone never listens without the page. It only asks a question. No start can give the yes for an action.
@MainActor
final class AssistantStart: ObservableObject {
    static let shared = AssistantStart()
    @Published private(set) var wanted: Date?
    /// From the page of a recording. The page opens, and the microphone stays off.
    @Published private(set) var opened = 0
    func open() { opened += 1 }

    func ask(at time: Date = .now) { wanted = time }

    /// One time for each start.
    func take() -> Date? {
        defer { wanted = nil }
        return wanted
    }
}
