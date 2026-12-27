import COpus
import COpusEncoding
import Foundation

/// Makes Opus packets of 20 ms from 16 kHz mono sound. One encoder for a whole recording, as `LiveOpusStream` is one decoder.
public final class OpusVoiceEncoder {
    public static let packetSamples = 320
    static let bitsPerSecond: Int32 = 32_000

    public enum Problem: Error, Equatable { case unavailable(Int32), wrongLength(Int), failed(Int32) }

    private let encoder: OpaquePointer
    private var output = [UInt8](repeating: 0, count: OpusDecoder.maximumPacketBytes)

    public init() throws {
        var code: Int32 = 0
        guard let encoder = opus_encoder_create(Int32(OpusDecoder.sampleRate), Int32(OpusDecoder.channels), OPUS_APPLICATION_VOIP, &code) else { throw Problem.unavailable(code) }
        self.encoder = encoder
        let result = chinwaggle_opus_set_bitrate(encoder, Self.bitsPerSecond)
        guard result == OPUS_OK else { throw Problem.unavailable(result) }
    }

    deinit { opus_encoder_destroy(encoder) }

    /// Exactly `packetSamples` samples.
    public func encode(_ samples: [Float]) throws -> Data {
        guard samples.count == Self.packetSamples else { throw Problem.wrongLength(samples.count) }
        let count = opus_encode_float(encoder, samples, Int32(samples.count), &output, Int32(output.count))
        guard count > 0 else { throw Problem.failed(count) }
        return Data(output.prefix(Int(count)))
    }
}
