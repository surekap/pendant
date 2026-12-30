import Domain
import Foundation

/// What the screen of the iPhone says about the sound of a live session. The time always comes from outside.
public struct LiveWatch: Sendable {
    public enum State: Equatable, Sendable {
        case live
        /// No speech came since the start.
        case waiting
        case noNewAudio
        /// The Pendant still sends sound from before the start, and the newest of it is so old.
        case olderFirst(minutes: Int)
        case wrongClock, noPendant
    }

    /// The last page of any kind. Before the first one, the start of the session.
    private var lastPage: Date
    private var lastChunk: Date?
    private var older: (seconds: Int, at: Date)?
    private var wrongClock: Date?

    public init(start: Date) { lastPage = start }

    public mutating func take(_ result: PendantStreamSource.Result, now: Date) {
        lastPage = now
        switch result {
        case .chunk: lastChunk = now
        case .older(let seconds): older = (seconds, now)
        case .wrongClock: wrongClock = now
        case .nothing: break
        }
    }

    public func state(now: Date, isConnected: Bool) -> State {
        func isRecent(_ date: Date?) -> Bool { date.map { now.timeIntervalSince($0) < LiveLimits.liveState } ?? false }
        if isRecent(lastChunk) { return .live }
        if isRecent(wrongClock) { return .wrongClock }
        if let older, isRecent(older.at) { return .olderFirst(minutes: max(1, older.seconds / 60)) }
        if !isConnected { return .noPendant }
        return lastChunk == nil ? .waiting : .noNewAudio
    }

    /// No page came for a long time.
    public func isOver(now: Date) -> Bool { now.timeIntervalSince(lastPage) >= LiveLimits.end }
}
