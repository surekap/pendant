import Foundation

/// The times and sizes of a live session.
public enum LiveLimits {
    public static let chunksInRequest = 20
    public static let bodyBytes = 1024 * 1024
    /// Audio that ended longer ago is not live any more.
    public static let liveAge: TimeInterval = 30
    /// How much audio waits on the iPhone for the Mac.
    public static let waitingAudio: TimeInterval = 60
    /// Without new audio, a request goes after this time, so that the Mac knows the state.
    public static let quietRequest: TimeInterval = 3
    /// How long the Mac waits for a missing chunk.
    public static let missingChunk: TimeInterval = 3
    /// "Live" stays this long after the last new audio.
    public static let liveState: TimeInterval = 10
    public static let noContact: TimeInterval = 15
    /// A session ends when no page came for this time.
    public static let end: TimeInterval = 15 * 60
    public static let textKept: TimeInterval = 7 * 24 * 60 * 60
}

/// One piece of live audio. It is only a copy: it never confirms a page, and nothing is erased because of it.
public struct LiveChunk: Codable, Equatable, Sendable {
    /// The page index on the Pendant.
    public let number: Int
    /// The last page before this one that had audio, sent or not. When the Mac does not have it, audio is missing. Pages
    /// without sound between the two are no loss.
    public let previous: Int
    public let start: Date
    /// The length, at 16 kHz.
    public let samples: Int
    public let packets: [Data]

    public init(number: Int, previous: Int, start: Date, samples: Int, packets: [Data]) {
        (self.number, self.previous, self.start, self.samples, self.packets) = (number, previous, start, samples, packets)
    }

    public var duration: TimeInterval { Double(samples) / 16_000 }
    public var end: Date { start.addingTimeInterval(duration) }

    var isValid: Bool {
        number >= 0 && previous < number && (1...16_000 * 60).contains(samples) && (0...4_102_444_800).contains(start.timeIntervalSince1970) // up to the year 2100
            && packets.allSatisfy { !$0.isEmpty && $0.count <= 1_275 }
    }
}

public enum LivePhoneState: String, Codable, Sendable {
    case live, catchingUp, noNewAudio, wrongClock, ended
}

/// `POST /v1/live`. Without chunks it only tells the state.
public struct LiveRequest: Codable, Equatable, Sendable {
    public static let opus = "opus-16k-mono"

    public let session: UUID
    public let source: String
    public let codec: String
    public let state: LivePhoneState
    /// How old the audio is that arrives now, while the Pendant still sends old pages.
    public let olderSeconds: Int?
    public let chunks: [LiveChunk]

    public init(session: UUID, source: String, codec: String = Self.opus, state: LivePhoneState, olderSeconds: Int? = nil, chunks: [LiveChunk]) {
        (self.session, self.source, self.codec, self.state, self.olderSeconds, self.chunks) = (session, source, codec, state, olderSeconds, chunks)
    }

    public var isValid: Bool {
        codec == Self.opus && chunks.count <= LiveLimits.chunksInRequest && chunks.allSatisfy(\.isValid) && (olderSeconds ?? 0) >= 0
    }
}

/// It has no hash on purpose: it can never be taken for the confirmation of a page.
public struct LiveAnswer: Codable, Equatable, Sendable {
    /// The highest chunk number that the Mac took in this session.
    public let taken: Int?
    /// The user pressed Stop on the Mac.
    public let stop: Bool

    public init(taken: Int?, stop: Bool) { (self.taken, self.stop) = (taken, stop) }
}
