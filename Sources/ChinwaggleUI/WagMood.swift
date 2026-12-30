import Foundation

/// What Wag shows. Each mood is a state of the app, not a feeling for decoration (design section 6.1).
public enum WagMood: String, CaseIterable, Sendable {
    /// All is connected.
    case hello
    /// The app waits for sound.
    case listening
    /// Live audio arrives, or a note is recorded.
    case live
    /// The Mac makes a text.
    case macWrites
    /// No recorder is near.
    case noDevice
    /// The Mac does not answer. The text next to it is plain.
    case macNotReached
    /// A step went well.
    case done
    /// A privacy screen. Wag is small and says nothing.
    case hush

    /// The mouth: the heights of its bars, each from 0 to 1. No bars means a smile (`done`) or a closed mouth (`hush`).
    /// With a sound level (0 to 1), five bars follow it, so the mouth shows that sound arrives.
    public func bars(level: Double? = nil) -> [Double] {
        if let level {
            let loud = level.isFinite ? min(1, max(0, level)) : 0
            return [0.45, 0.8, 1, 0.8, 0.45].map { $0 * (0.25 + 0.75 * loud) }
        }
        switch self {
        case .hello: return [0.25, 0.6, 1, 0.6, 0.25]
        case .listening: return [0.1, 0.1, 0.1, 0.1, 0.1]
        case .live: return [0.45, 1, 0.55, 0.85, 0.3]
        case .macWrites: return [0.1, 0.1, 0.1]
        case .noDevice: return [0.05, 0.05, 0.05]
        case .macNotReached: return [0.15, 0.5, 0.2, 0.6, 0.15]
        case .done, .hush: return []
        }
    }

    /// How far the chin is turned when it is still, in degrees.
    public var chinAngle: Double {
        switch self {
        case .hello: -6
        case .live: -14
        case .macNotReached: 8
        case .noDevice: 10
        case .listening, .macWrites, .done, .hush: 0
        }
    }

    /// The chin wags when Wag gets this mood.
    public var wags: Bool { self == .hello || self == .live || self == .done }
}

/// The owner can turn Wag off. Then no screen shows Wag or one of its lines, only the plain facts.
public enum WagSwitch {
    public static let key = "Look.showsWag"
}
