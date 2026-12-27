import COpus
import Foundation

/// One Opus decoder for a whole live session. `OpusDecoder` begins anew at each call, which can click between two pieces.
public final class LiveOpusStream {
    private let decoder: OpaquePointer
    private var frame = [Float](repeating: 0, count: OpusDecoder.maximumFrameSamples)

    public init() throws {
        var code: Int32 = 0
        guard let decoder = opus_decoder_create(Int32(OpusDecoder.sampleRate), Int32(OpusDecoder.channels), &code) else { throw OpusDecoder.Error.decoderUnavailable(code: code) }
        self.decoder = decoder
    }

    deinit { opus_decoder_destroy(decoder) }

    /// A packet that cannot be decoded gives 20 ms of silence, so that the times after it stay about right.
    public func decode(_ packets: [Data]) -> [Float] {
        packets.reduce(into: []) { samples, packet in
            let count = packet.isEmpty || packet.count > OpusDecoder.maximumPacketBytes ? 0 : packet.withUnsafeBytes { bytes in
                opus_decode_float(decoder, bytes.bindMemory(to: UInt8.self).baseAddress, Int32(packet.count), &frame, Int32(OpusDecoder.maximumFrameSamples), 0)
            }
            samples += count > 0 ? Array(frame.prefix(Int(count))) : Array(repeating: 0, count: 320)
        }
    }
}
