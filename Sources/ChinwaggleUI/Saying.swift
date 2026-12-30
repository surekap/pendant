import Foundation

/// A plain fact, and a line of Wag for it. The fact is always shown. The line is only shown when Wag is on.
/// Never make a `Saying` with a quip for a warning, an error about data or a privacy text: give those as plain text.
public struct Saying: Equatable, Sendable {
    public let fact: String
    public let quip: String?

    public init(fact: String, quip: String? = nil) {
        self.fact = fact
        self.quip = quip
    }

    /// The large line.
    public func title(showsWag: Bool) -> String { showsWag ? quip ?? fact : fact }

    /// The small line below it: the fact, when the large line is Wag's.
    public func detail(showsWag: Bool) -> String? { showsWag && quip != nil ? fact : nil }

    /// The list has no recordings. `fact` says where they come from, in the words of each app.
    public static func emptyList(fact: String) -> Saying { Saying(fact: fact, quip: "Nothing yet. I\u{2019}m all ears.") }

    /// A recording waits for its text.
    public static let macWrites = Saying(fact: "Your Mac hasn\u{2019}t written the text yet. You can listen now.", quip: "The Mac is writing it up.")

    public static let noSpeech = Saying(fact: "There is no speech in this recording.", quip: "Nobody said a word. Rare, I know.")

    /// After a recording of an hour or more. `duration` is the text of its length, for example "1 h 12 min".
    public static func longTalk(_ duration: String) -> Saying { Saying(fact: duration, quip: "\(duration). That was a proper natter.") }
}
