import Domain
import Foundation

/// Puts the chunks of a live session in order and makes sound of them, without a hole. It drops repeated chunks, waits a
/// short time for a missing one, and then says that audio is missing.
public struct LiveTrack {
    /// Smaller steps come from rough page times.
    private static let smallStep: TimeInterval = 0.25
    private static let longPause: TimeInterval = 5

    private let decoder = try? LiveOpusStream()
    private var pending: [Int: LiveChunk] = [:]
    /// The highest chunk number that was played, and where its sound ends.
    private var played: Int?
    private var end: Date?
    private var missingSince: Date?

    public init() {}

    /// The same session goes on after it ended.
    init(after old: LiveTrack) { (played, end) = (old.played, old.end) }

    public func isNew(_ chunk: LiveChunk) -> Bool { chunk.number > played ?? -1 && pending[chunk.number] == nil }

    /// False when the chunk is not new.
    public mutating func add(_ chunk: LiveChunk) -> Bool {
        guard isNew(chunk) else { return false }
        pending[chunk.number] = chunk
        return true
    }

    /// `.audio` and `.gap`. `waits`: not when the session ends.
    public mutating func play(_ now: Date, waits: Bool) -> [LiveEvent] {
        var events: [LiveEvent] = []
        while let chunk = pending.values.min(by: { $0.number < $1.number }) {
            let step = end.map { chunk.start.timeIntervalSince($0) } ?? 0
            let isMissing = played.map { chunk.previous > $0 } ?? false && step > Self.smallStep
            if isMissing, waits {
                let since = missingSince ?? now
                missingSince = since
                guard now.timeIntervalSince(since) >= LiveLimits.missingChunk else { break }
            }
            missingSince = nil
            pending[chunk.number] = nil
            played = chunk.number
            events += play(chunk, step: step, isMissing: isMissing)
        }
        return events
    }

    private mutating func play(_ chunk: LiveChunk, step: TimeInterval, isMissing: Bool) -> [LiveEvent] {
        var events: [LiveEvent] = [], start = end ?? chunk.start
        if step > Self.smallStep {
            if isMissing { events.append(.gap(from: start, to: chunk.start)) }
            let silence = step <= Self.longPause ? step : 1
            events.append(.audio(Array(repeating: 0, count: Int((silence * 16_000).rounded())), at: start))
            start = chunk.start
        }
        let samples = decoder?.decode(chunk.packets) ?? Array(repeating: 0, count: chunk.samples)
        end = start.addingTimeInterval(Double(samples.count) / 16_000)
        events.append(.audio(samples, at: start))
        return events
    }
}
