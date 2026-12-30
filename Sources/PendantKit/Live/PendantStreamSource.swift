import Domain
import Foundation

/// A recorder that can give live audio. It is separate from the batch import of a recorder.
public protocol StreamSource: Sendable {
    /// The name in `LiveRequest.source`.
    var name: String { get }
}

/// Makes live chunks from pages that are stored already. It only reads what it gets: it cannot reach the vault, the upload
/// or the freeing.
public struct PendantStreamSource: StreamSource {
    public enum Result: Equatable, Sendable {
        case chunk(LiveChunk)
        /// The Pendant still sends old audio, which ended so long ago.
        case older(seconds: Int)
        /// The page has no usable time, so nobody can say if it is live.
        case wrongClock
        /// A page without audio that can be played, or one that was sent already.
        case nothing
    }

    /// The clocks of the Pendant and this device can differ a little.
    private static let clockDifference: TimeInterval = 60
    /// 2024: no Pendant is older. A clock that was never set shows a time long before.
    private static let firstTime = Date(timeIntervalSince1970: 1_704_067_200)
    /// In a catch-up the age of the pages falls quickly. With a clock that is behind, it stays the same.
    private static let sameAge: (difference: TimeInterval, time: TimeInterval, pages: Int) = (5, 60, 10)

    public let name = "limitless-pendant"
    private var sent: Set<Int> = []
    private var silent: Set<Int> = []
    /// Since when the old pages have about the same age.
    private var same: (age: TimeInterval, since: Date, pages: Int)?
    private var last: (identity: PendantPageIdentity, end: Date)?

    /// Sound from after this time counts as live, also when it comes late: the iPhone was locked, or the connection was away.
    private let since: Date?

    public init(since: Date? = nil) { self.since = since }

    public mutating func take(_ page: PendantPageIngestion, now: Date) -> Result {
        guard let summary = page.summary else { return .nothing }
        let identity = switch page.result { case .stored(let record), .duplicate(let record): record.identity }
        var ignored: [PendantSessionDiagnostic] = []
        let packets = PendantSessionAssembler.keptPackets(in: PendantSessionPage(identity: identity, summary: summary), diagnostics: &ignored)
        let samples = packets.compactMap(OpusDecoder.sampleCount(of:)).reduce(0, +)
        guard samples > 0 else {
            if !summary.hasEncryptedAudio { silent.insert(identity.pageIndex) }
            return .nothing
        }

        guard let start = start(of: identity, summary) else { return .wrongClock }
        var previous = identity.pageIndex - 1
        while silent.contains(previous) { previous -= 1 }
        let chunk = LiveChunk(number: identity.pageIndex, previous: previous, start: start, samples: samples, packets: packets)
        last = (identity, chunk.end)
        let age = now.timeIntervalSince(chunk.end)
        guard age > -Self.clockDifference, start > Self.firstTime else { return .wrongClock }
        guard age < LiveLimits.liveAge || since.map({ chunk.end > $0 }) ?? false else { return staysTheSame(age, now) ? .wrongClock : .older(seconds: Int(age)) }
        same = nil
        guard sent.insert(chunk.number).inserted else { return .nothing }
        if sent.count + silent.count > 1_000 {
            sent = sent.filter { $0 > chunk.number - 500 }
            silent = silent.filter { $0 > chunk.number - 500 }
        }
        return .chunk(chunk)
    }

    private mutating func staysTheSame(_ age: TimeInterval, _ now: Date) -> Bool {
        guard let old = same, abs(old.age - age) < Self.sameAge.difference else {
            same = (age, now, 1)
            return false
        }
        same = (old.age, old.since, old.pages + 1)
        return now.timeIntervalSince(old.since) >= Self.sameAge.time && old.pages + 1 >= Self.sameAge.pages
    }

    private func start(of page: PendantPageIdentity, _ summary: FlashPageSummary) -> Date? {
        if let time = summary.timestamp { return Date(timeIntervalSince1970: Double(time) / 1_000) }
        guard let last, last.identity.pageIndex + 1 == page.pageIndex, last.identity.sessionID == page.sessionID, last.identity.runID == page.runID else { return nil }
        return last.end
    }
}
