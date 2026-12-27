#if canImport(AVFAudio)
import AVFAudio
import Foundation

/// Changes what the microphone gives into 16 kHz mono. One for each start of the engine.
public final class SoundConverter {
    private static let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    private let converter: AVAudioConverter

    public init?(from format: AVAudioFormat) {
        guard let converter = AVAudioConverter(from: format, to: Self.format) else { return nil }
        self.converter = converter
        // The call mode of iOS can give many channels. The first one is the voice.
        if format.channelCount > 2 { converter.channelMap = [0] } else { converter.downmix = true }
    }

    public func convert(_ buffer: AVAudioPCMBuffer) -> [Float] {
        let room = AVAudioFrameCount(Double(buffer.frameLength) * 16_000 / buffer.format.sampleRate) + 512
        guard buffer.frameLength > 0, let output = AVAudioPCMBuffer(pcmFormat: Self.format, frameCapacity: room) else { return [] }
        nonisolated(unsafe) var next: AVAudioPCMBuffer? = buffer // the converter calls the block at once, on this thread
        var problem: NSError?
        converter.convert(to: output, error: &problem) { _, status in
            defer { next = nil }
            status.pointee = next == nil ? .noDataNow : .haveData
            return next
        }
        guard problem == nil, let samples = output.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: samples, count: Int(output.frameLength)))
    }
}

/// The converter of one tap. The rate can change between two buffers. Used only on the thread of the tap.
public final class TapConverter {
    private var converter: SoundConverter?
    private var format: AVAudioFormat?

    public init() {}

    public func convert(_ buffer: AVAudioPCMBuffer) -> [Float] {
        if format != buffer.format { (converter, format) = (SoundConverter(from: buffer.format), buffer.format) }
        return converter?.convert(buffer) ?? []
    }
}

/// Measures what the microphone gives, before any change, so that the log shows where a voice is lost. It keeps no sound.
public final class InputMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var meters: [(name: String, meter: SoundMeter)] = []

    public init() {}

    /// `source`: the port and the mode. Never the name of a headset.
    public func add(_ buffer: AVAudioPCMBuffer, from source: String) {
        let format = buffer.format, count = Int(buffer.frameLength), step = buffer.stride, rate = Int(format.sampleRate)
        guard count > 0, rate >= 8_000 else { return }
        let kind = switch format.commonFormat {
        case .pcmFormatFloat32: "float32"
        case .pcmFormatInt16: "int16"
        default: "other"
        }
        for channel in 0..<min(2, Int(format.channelCount)) {
            let samples: [Float] = if let data = buffer.floatChannelData?[channel] { (0..<count).map { data[$0 * step] } }
                else if let data = buffer.int16ChannelData?[channel] { (0..<count).map { Float(data[$0 * step]) / 32_768 } } else { [] }
            let name = "rate=\(rate) channels=\(format.channelCount) format=\(kind) channel=\(channel + 1) \(source)"
            lock.withLock {
                let place = meters.firstIndex { $0.name == name } ?? meters.count
                if place == meters.count { meters.append((name, SoundMeter(rate: rate))) }
                meters[place].meter.add(samples)
            }
        }
    }

    /// One for each format, channel and source.
    public func lines() -> [String] { lock.withLock { meters.map { "\($0.name) \($0.meter.numbers)" } } }
}
#endif
