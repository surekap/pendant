import Domain
import Foundation

/// The iPhone's side of a live session: what waits for the Mac, and what the screen says. It has no access to the safe
/// copy. The app calls `tick` each second and after each page; the time always comes from outside.
@MainActor
public final class LiveSender {
    public enum State: Equatable, Sendable {
        case live, catchingUp(minutes: Int), noNewAudio, wrongClock, macDoesNotAnswer, macTooOld, ended
    }
    public enum Reply: Sendable { case taken(LiveAnswer), notFound, wrongKey, failed }

    private struct Session {
        let id = UUID()
        var waiting: [LiveChunk] = []
        /// The last page of any kind. Before the first one, the start of the session.
        var lastPage: Date
        var lastChunk: Date?
        var lastTaken: Date?
        var older: (seconds: Int, at: Date)?
        var wrongClock: Date?
        var lastRequest: Date?
        var problem: State?
    }

    public private(set) var state = State.ended
    public var isOn: Bool { session != nil }
    private let source: String
    private let send: @Sendable (LiveRequest) async -> Reply
    private var session: Session?
    private var isSending = false
    /// The goodbye of a session that ended while another request was running.
    private var goodbye: LiveRequest?

    public init(source: String = PendantStreamSource().name, send: @escaping @Sendable (LiveRequest) async -> Reply) {
        (self.source, self.send) = (source, send)
    }

    public func start(now: Date) {
        session = Session(lastPage: now)
        updateState(now)
    }

    public func take(_ result: PendantStreamSource.Result, now: Date) {
        guard session != nil else { return }
        session?.lastPage = now
        switch result {
        case .chunk(let chunk):
            session?.lastChunk = now
            session?.waiting.append(chunk)
            while let waiting = session?.waiting, waiting.count > 1, waiting.reduce(0, { $0 + $1.duration }) > LiveLimits.waitingAudio {
                session?.waiting.removeFirst()
            }
        case .older(let seconds): session?.older = (seconds, now)
        case .wrongClock: session?.wrongClock = now
        case .nothing: break
        }
        updateState(now)
    }

    /// Sends what waits, or only the state when it is time for that. One request at a time.
    public func tick(now: Date) async {
        guard let session, !isSending else { return updateState(now) }
        guard now.timeIntervalSince(session.lastPage) < LiveLimits.end else { return await stop(now: now) }
        isSending = true
        var goesOn = true
        while goesOn, let request = nextRequest(now) { goesOn = await handle(request, now: now) }
        isSending = false
        updateState(now)
        await sayGoodbye()
    }

    public func stop(now: Date) async {
        guard let session else { return }
        goodbye = request(session, .ended)
        self.session = nil
        state = .ended
        await sayGoodbye()
    }

    private func sayGoodbye() async {
        guard !isSending, let request = goodbye else { return }
        goodbye = nil
        isSending = true
        _ = await send(request) // when it fails, the Mac ends the session by its own rules
        isSending = false
    }

    private func nextRequest(_ now: Date) -> LiveRequest? {
        guard let session else { return nil }
        let pause = session.lastRequest.map { now.timeIntervalSince($0) } ?? .infinity
        // After a problem, not each second.
        guard pause >= LiveLimits.quietRequest || (!session.waiting.isEmpty && session.problem == nil) else { return nil }
        return request(session, phoneState(session, now))
    }

    private func request(_ session: Session, _ state: LivePhoneState) -> LiveRequest {
        LiveRequest(session: session.id, source: source, state: state, olderSeconds: state == .catchingUp ? session.older?.seconds : nil,
                    chunks: Array(session.waiting.prefix(LiveLimits.chunksInRequest)))
    }

    /// True when the next request can go at once.
    private func handle(_ request: LiveRequest, now: Date) async -> Bool {
        session?.lastRequest = now
        let reply = await send(request)
        guard session?.id == request.session else { return false } // it ended meanwhile
        switch reply {
        case .taken(let answer):
            session?.problem = nil
            guard !answer.stop else {
                session = nil
                state = .ended
                return false
            }
            let taken = Set(request.chunks.map(\.number).filter { $0 <= answer.taken ?? -1 })
            guard !taken.isEmpty else { return false }
            session?.waiting.removeAll { taken.contains($0.number) }
            session?.lastTaken = now
            return true
        case .notFound: session?.problem = .macTooOld
        case .wrongKey, .failed: session?.problem = .macDoesNotAnswer
        }
        return false
    }

    private static func isRecent(_ date: Date?, _ now: Date) -> Bool { date.map { now.timeIntervalSince($0) < LiveLimits.liveState } ?? false }

    private func phoneState(_ session: Session, _ now: Date) -> LivePhoneState {
        if Self.isRecent(session.lastChunk, now) { return .live }
        if Self.isRecent(session.wrongClock, now) { return .wrongClock }
        return Self.isRecent(session.older?.at, now) ? .catchingUp : .noNewAudio
    }

    private func updateState(_ now: Date) {
        guard let session else { return }
        if Self.isRecent(session.lastTaken, now) { return state = .live }
        if let problem = session.problem { return state = problem }
        state = switch phoneState(session, now) {
        case .wrongClock: .wrongClock
        case .catchingUp: .catchingUp(minutes: max(1, (session.older?.seconds ?? 0) / 60))
        case .live, .noNewAudio, .ended: .noNewAudio
        }
    }
}
