import Foundation

/// What a stretch of time that the user selected in a recording has for a cut or a delete.
public enum StretchSound: Equatable, Sendable {
    /// At least one second of sound: its place in the audio.
    case range(from: TimeInterval, to: TimeInterval)
    /// The stretch is in the recording, but only where nothing was recorded.
    case noSound
    /// Less than one second of sound, however long the stretch is on the clock.
    case tooShort
    /// Before or after the recording.
    case outside
    /// There is sound at that time, but the clock of the pages does not say where it is in the audio.
    case unclear

    public enum Action: Sendable { case cut, delete }

    /// Why the stretch cannot be cut out or deleted. Nil when it can.
    public func problem(for action: Action) -> String? {
        switch self {
        case .range: nil
        case .noSound: "There is no sound in that stretch, so there is nothing to \(action == .cut ? "cut out" : "delete")."
        case .tooShort: "Select at least one second of sound."
        case .outside: "Select a stretch inside one recording"
        case .unclear: "The clock times of this recording do not fit its audio there, so the stretch cannot be found for certain."
        }
    }

    /// The length of the sound, when it differs by more than a second from the length on the clock.
    public func soundSeconds(differingFrom clock: TimeInterval) -> TimeInterval? {
        guard case .range(let from, let to) = self, abs(clock - (to - from)) > 1 else { return nil }
        return to - from
    }
}

public extension LibraryRecording {
    /// The sound of this recording in a stretch of time. A stretch is never made longer to find sound. `audioSeconds`
    /// is the length of the audio file when known.
    func sound(in stretch: DateInterval, audioSeconds: TimeInterval? = nil) -> StretchSound {
        // A time of day is exact to a few ten-millionths of a second only, so one second needs a little room.
        let none = 0.001, enough = 1 - none
        if let from = audioOffset(atWallClock: stretch.start, edge: .start, audioSeconds: audioSeconds),
           let to = audioOffset(atWallClock: stretch.end, edge: .end, audioSeconds: audioSeconds), to - from >= enough {
            return .range(from: from, to: to)
        }
        let bursts = bursts(audioSeconds: audioSeconds)
        let heard = bursts.reduce(0.0) { sum, burst in
            sum + max(0, min(burst.wallEnd, stretch.end).timeIntervalSince(max(burst.wallStart, stretch.start)))
        }
        if heard >= enough { return .unclear }
        if heard > none { return .tooShort }
        if clockAnchors.contains(where: { $0.wallTime >= stretch.start && $0.wallTime.timeIntervalSince(stretch.end) < -none }) { return .unclear }
        guard let first = bursts.map(\.wallStart).min(), let last = bursts.map(\.wallEnd).max(),
              stretch.start < last, stretch.end > first else { return .outside }
        return .noSound
    }
}
