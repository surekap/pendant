import Foundation

/// One step of the welcome tour.
public struct TourStep: Identifiable, Equatable, Sendable {
    public struct Line: Equatable, Sendable {
        /// The name of a system symbol.
        public let symbol: String
        public let text: String
        public init(_ symbol: String, _ text: String) {
            self.symbol = symbol
            self.text = text
        }
    }

    public let id: String
    public let mood: WagMood
    /// What Wag says, in its speech bubble. Nil for a plain step.
    public let wagSays: String?
    public let title: String
    public let lines: [Line]
    /// The main button. Without an `action` it only goes on.
    public let button: String
    /// The app does something for this step (it opens a screen, or it asks for a permission). The text of the step
    /// must say what and why, because the question of the system comes directly after the tap.
    public let hasAction: Bool
    /// A step about privacy or data: no humour, Wag is small and says nothing.
    public let isPlain: Bool

    public init(id: String, mood: WagMood, wagSays: String? = nil, title: String, lines: [Line], button: String = "Continue", hasAction: Bool = false) {
        self.id = id
        self.mood = mood
        self.wagSays = wagSays
        self.title = title
        self.lines = lines
        self.button = button
        self.hasAction = hasAction
        isPlain = false
    }

    /// A step about privacy or data. It cannot have a line of Wag.
    public init(plain id: String, title: String, lines: [Line], button: String = "Continue", hasAction: Bool = false) {
        self.id = id
        mood = .hush
        wagSays = nil
        self.title = title
        self.lines = lines
        self.button = button
        self.hasAction = hasAction
        isPlain = true
    }
}
