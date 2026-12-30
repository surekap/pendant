import SwiftUI

/// How long things move (design section 6.5). With Reduce Motion, every change is a short fade and nothing repeats.
public enum LookMotion {
    public enum Kind: Sendable {
        /// A press, a blink, a highlight.
        case small
        /// A row, a bar, a state that changes.
        case normal
        /// A screen or a page of the onboarding.
        case large
    }

    public static let fade = 0.2

    public static func duration(_ kind: Kind, reduce: Bool) -> Double {
        if reduce { return fade }
        switch kind {
        case .small: return 0.16
        case .normal: return 0.3
        case .large: return 0.45
        }
    }

    public static func change(_ kind: Kind, reduce: Bool) -> Animation {
        if reduce { return .easeInOut(duration: fade) }
        switch kind {
        case .small: return .easeOut(duration: duration(kind, reduce: false))
        case .normal, .large: return .spring(duration: duration(kind, reduce: false), bounce: 0.15)
        }
    }

    /// May something move again and again (a blink, a wag)?
    public static func repeats(reduce: Bool) -> Bool { !reduce }
}
