import Domain
import Foundation

/// Makes live chunks from the sound of a microphone, in the same form as the pages of the Pendant give them. It gets copies:
/// the recorder has the sound already.
public struct MicrophoneStreamSource: StreamSource {
    private static let chunkSamples = 8_000 // half a second
    /// A longer jump of the clock is a pause of the recording. See `SoundPartWriter`.
    private static let largestJump: TimeInterval = 0.5

    public let name = "microphone"
    private let encoder = try? OpusVoiceEncoder()
    private var waiting: [Float] = []
    /// Of the first sample that waits.
    private var start: SoundTime?
    /// The end of the last buffer.
    private var last: SoundTime?
    private var number = 0

    public init() {}

    /// Pauses are no missing sound: nothing was recorded there. So each chunk follows the one before it.
    public mutating func take(_ buffer: SoundBuffer) -> [LiveChunk] {
        guard !buffer.samples.isEmpty else { return [] }
        var chunks: [LiveChunk?] = []
        if let last, buffer.start.seconds(since: last) > Self.largestJump { chunks.append(rest()) }
        if waiting.isEmpty { start = buffer.start }
        waiting += buffer.samples
        last = buffer.start.adding(buffer.seconds)
        while waiting.count >= Self.chunkSamples {
            chunks.append(chunk(Self.chunkSamples))
            start = last?.adding(-Double(waiting.count) / Double(OpusDecoder.sampleRate))
        }
        return chunks.compactMap { $0 }
    }

    /// The sound that is not yet a whole chunk, for the end of the session.
    public mutating func rest() -> LiveChunk? { waiting.isEmpty ? nil : chunk(waiting.count) }

    private mutating func chunk(_ count: Int) -> LiveChunk? {
        let size = OpusVoiceEncoder.packetSamples
        let sound = Array(waiting.prefix(count)) + Array(repeating: 0, count: (size - count % size) % size)
        waiting.removeFirst(count)
        defer { number += 1 }
        guard let encoder, let start else { return nil }
        let packets = stride(from: 0, to: sound.count, by: size).compactMap { try? encoder.encode(Array(sound[$0..<$0 + size])) }
        guard packets.count == sound.count / size else { return nil }
        return LiveChunk(number: number, previous: number - 1, start: start.wall, samples: sound.count, packets: packets)
    }
}
