import Foundation

/// Sound from a microphone: 16 kHz mono, with the time of its first sample.
public struct SoundBuffer: Equatable, Sendable {
    public var samples: [Float]
    public var start: SoundTime
    /// What the microphone gave, before the change to 16 kHz.
    public var inputRate: Double
    public var latency: Double

    public init(samples: [Float], start: SoundTime, inputRate: Double, latency: Double) {
        (self.samples, self.start, self.inputRate, self.latency) = (samples, start, inputRate, latency)
    }

    public var seconds: TimeInterval { Double(samples.count) / Double(OpusDecoder.sampleRate) }
}

/// Cuts the sound of one recording into parts of 5 seconds. A crash loses only the part that is not full.
/// It is not safe for more than one thread: `MicrophoneRecorder` uses it on one queue.
public final class SoundPartWriter {
    public static let partSamples = 80_000
    /// The times of iOS are not exact. A longer jump means that sound is missing.
    static let largestJump: TimeInterval = 0.5

    private let recording: UUID
    private let save: (SoundPart) throws -> Void
    private let encoder: OpusVoiceEncoder
    private var number = 0
    private var waiting: [Float] = []
    /// Of the first sample that waits.
    private var start: SoundTime?
    private var inputRate = 0.0, latency = 0.0
    /// The end of the last buffer.
    private var last: SoundTime?
    private var gap: SoundPart.Gap?
    private var isEnded = false

    public init(recording: UUID, save: @escaping (SoundPart) throws -> Void) throws {
        (self.recording, self.save) = (recording, save)
        encoder = try OpusVoiceEncoder()
    }

    /// Throws when a part could not be saved. Its sound stays here, and `end` tries again.
    public func add(_ buffer: SoundBuffer) throws {
        guard !isEnded, !buffer.samples.isEmpty else { return }
        if let last, buffer.start.seconds(since: last) > Self.largestJump { try pause(.lost) }
        if !waiting.isEmpty, buffer.inputRate != inputRate { try saveAll() }
        (inputRate, latency) = (buffer.inputRate, buffer.latency)
        if waiting.isEmpty { start = buffer.start }
        waiting += buffer.samples
        last = buffer.start.adding(buffer.seconds)
        while waiting.count >= Self.partSamples {
            try save(Self.partSamples)
            // The clock counts, not the number of samples: a microphone runs a little faster or slower.
            start = buffer.start.adding(buffer.seconds - Double(waiting.count) / Double(OpusDecoder.sampleRate))
        }
    }

    /// The sound stops here for a time. The next part says why.
    public func pause(_ reason: SoundPart.Gap) throws {
        guard !isEnded else { return }
        try saveAll()
        last = nil
        if number > 0, gap == nil { gap = reason }
    }

    /// A recording without sound gets no end, so it has no file.
    public func end(_ reason: SoundPart.End, at time: SoundTime) throws {
        guard !isEnded else { return }
        isEnded = true
        try saveAll()
        guard number > 0 else { return }
        try save(SoundPart(header: .init(recording: recording, number: number, start: time, samples: 0, inputRate: inputRate, latency: latency, end: reason), packets: []))
    }

    private func saveAll() throws {
        while !waiting.isEmpty { try save(min(waiting.count, Self.partSamples)) }
    }

    private func save(_ count: Int) throws {
        guard let start else { return }
        let size = OpusVoiceEncoder.packetSamples
        let sound = Array(waiting.prefix(count)) + Array(repeating: 0, count: (size - count % size) % size)
        let packets = try stride(from: 0, to: sound.count, by: size).map { try encoder.encode(Array(sound[$0..<$0 + size])) }
        try save(SoundPart(header: .init(recording: recording, number: number, start: start, samples: count, inputRate: inputRate, latency: latency, gapBefore: gap), packets: packets))
        waiting.removeFirst(count)
        self.start = start.adding(Double(count) / Double(OpusDecoder.sampleRate))
        (number, gap) = (number + 1, nil)
    }
}
