import Domain
import Foundation

/// What happens in a live session, in order. The Live page uses it now. The Mac gateway can offer it to other apps later.
public enum LiveEvent: Sendable {
    case began(UUID, Date)
    /// 16 kHz, mono. The sound goes on without a hole, except for the middle of a long pause.
    case audio([Float], at: Date)
    /// Audio of this time did not come. The safe copy still has it.
    case gap(from: Date, to: Date)
    case state(LiveMacState)
    case ended(UUID, Date)
}

public enum LiveMacState: Equatable, Sendable {
    case none, live, catchingUp(minutes: Int), noNewAudio, wrongClock, noContact
}

/// The Mac's side of a live session: it puts the audio in order and knows the state. It stores nothing and confirms
/// nothing. There is one session at a time.
public actor LiveHub {
    private struct Session {
        let id: UUID
        var track = LiveTrack()
        /// The highest chunk number that came.
        var taken: Int?
        var contact: Date
        var lastChunk: Date?
        /// The last sign of any page, old or new.
        var lastPage: Date
        var phone = LivePhoneState.noNewAudio
        var olderSeconds = 0
    }

    public nonisolated let events: AsyncStream<LiveEvent>
    private let continuation: AsyncStream<LiveEvent>.Continuation
    private var session: Session?
    /// The session that ended last. When it goes on, the hub knows if audio is missing.
    private var ended: Session?
    private var stopped: Set<UUID> = []
    private var state = LiveMacState.none

    public var hasSession: Bool { session != nil }

    public init() { (events, continuation) = AsyncStream.makeStream() }

    deinit { continuation.finish() }

    public func receive(_ request: LiveRequest, now: Date) -> LiveAnswer {
        guard !stopped.contains(request.session) else { return LiveAnswer(taken: nil, stop: true) }
        if session?.id != request.session {
            guard request.state != .ended else { return LiveAnswer(taken: nil, stop: false) }
            end(now)
            continuation.yield(.began(request.session, now))
        }
        var current = session ?? Session(id: request.session, contact: now, lastPage: now)
        if session == nil, let ended, ended.id == current.id { current.track = LiveTrack(after: ended.track) }
        current.contact = now
        current.phone = request.state
        current.olderSeconds = request.olderSeconds ?? 0
        if !request.chunks.isEmpty || request.state == .catchingUp || request.state == .wrongClock { current.lastPage = now }
        for chunk in request.chunks {
            current.taken = max(current.taken ?? chunk.number, chunk.number)
            if current.track.add(chunk) { current.lastChunk = now }
        }
        session = current
        let answer = LiveAnswer(taken: current.taken, stop: false)
        play(now, waits: request.state != .ended)
        if request.state == .ended { end(now) }
        updateState(now)
        return answer
    }

    /// The app calls this each second.
    public func tick(now: Date) {
        guard let session else { return }
        play(now, waits: true)
        if now.timeIntervalSince(session.lastPage) >= LiveLimits.end { end(now) }
        updateState(now)
    }

    /// The user pressed Stop on the Mac. The iPhone learns it from the answer to its next request.
    public func stop(now: Date) {
        guard let session else { return }
        stopped.insert(session.id)
        end(now)
        updateState(now)
    }

    private func end(_ now: Date) {
        guard let session else { return }
        self.session = nil
        ended = session
        continuation.yield(.ended(session.id, now))
    }

    private func play(_ now: Date, waits: Bool) {
        for event in session?.track.play(now, waits: waits) ?? [] { continuation.yield(event) }
    }

    private func updateState(_ now: Date) {
        let new = currentState(now)
        guard new != state else { return }
        state = new
        continuation.yield(.state(new))
    }

    private func currentState(_ now: Date) -> LiveMacState {
        guard let session else { return .none }
        if now.timeIntervalSince(session.contact) >= LiveLimits.noContact { return .noContact }
        if let last = session.lastChunk, now.timeIntervalSince(last) < LiveLimits.liveState { return .live }
        return switch session.phone {
        case .catchingUp: .catchingUp(minutes: max(1, session.olderSeconds / 60))
        case .wrongClock: .wrongClock
        case .live, .noNewAudio, .ended: .noNewAudio
        }
    }
}
