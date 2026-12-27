import Foundation

/// The engine gets all sound without a hole: when its clock jumps, Apple's engine loses words for a long time after that.
/// This finds the time in the session for a place in the sound.
public struct LiveTimeMap: Sendable {
    private var jumps: [(sound: TimeInterval, time: TimeInterval)] = []
    private var samples = 0

    public init() {}

    /// Sound that the engine gets next.
    public mutating func add(samples count: Int, at time: TimeInterval) {
        let sound = Double(samples) / 16_000
        if abs(time - self.time(sound, jumps.last)) > 0.01 || jumps.isEmpty { jumps.append((sound, time)) }
        samples += count
    }

    /// For a word. A time that is no number becomes the end of the sound. A word with a jump inside begins after it, because the engine gives a pause to the word that follows.
    public func range(_ start: TimeInterval, _ end: TimeInterval) -> ClosedRange<TimeInterval> {
        let end = end.isFinite ? end : Double(samples) / 16_000, start = start.isFinite ? start : end
        let jump = jumps.last { $0.sound < end } ?? jumps.first
        let last = time(end, jump)
        return min(last, time(max(start, jump?.sound ?? start), jump))...last
    }

    private func time(_ sound: TimeInterval, _ jump: (sound: TimeInterval, time: TimeInterval)?) -> TimeInterval {
        jump.map { $0.time + sound - $0.sound } ?? sound
    }
}
