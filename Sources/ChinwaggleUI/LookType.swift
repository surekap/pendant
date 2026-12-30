import SwiftUI

/// The titles of the look. Each follows a text style, so that it grows with the text size of the person.
public enum LookTitle: Sendable {
    /// The title of a screen (34 points on the iPhone).
    case screen
    /// The title of a recording or a step (28 points).
    case section
    /// The title of a card or an empty state (22 points).
    case card
}

extension Font {
    /// Titles use a serif, as on the website. This is the system serif until the owner permits Zilla Slab in the apps
    /// (design section 6.3): change only this function then.
    public static func lookTitle(_ size: LookTitle) -> Font {
        switch size {
        case .screen: .system(.largeTitle, design: .serif).weight(.semibold)
        case .section: .system(.title, design: .serif).weight(.semibold)
        case .card: .system(.title2, design: .serif).weight(.semibold)
        }
    }
}
