#if canImport(AVFoundation)
import AVFoundation
import Domain
import Foundation

/// The device code for files, in both apps: a sound file becomes sound parts. What was decided about it is here, so that an
/// import can go on after a stop of the app.
public struct ImportPlan: Codable, Equatable, Sendable, Identifiable {
    /// The Mac makes one WAV of a recording, and a WAV has room for about 37 hours.
    static let longest: TimeInterval = 36 * 3_600

    public var name: String
    public var sha256: String
    public var seconds: TimeInterval
    /// From the file or from a person, never a guess. `timeFrom` says which.
    public var start: Date
    public var timeFrom: SoundPart.TimeSource
    /// "Plaud" or "Imported".
    public var device: String

    public init(file: SoundFile, start: Date, timeFrom: SoundPart.TimeSource, device: String) {
        (name, sha256, seconds) = (file.name, file.sha256, file.seconds)
        (self.start, self.timeFrom, self.device) = (start, timeFrom, device)
    }

    /// From what the parts of a cut-off import say.
    init(name: String, sha256: String, start: Date, timeFrom: SoundPart.TimeSource, device: String) {
        (self.name, self.sha256, seconds, self.start, self.timeFrom, self.device) = (name, sha256, 0, start, timeFrom, device)
    }

    /// The same file gives the same recording, in both apps and with every name.
    public var id: UUID { Self.id(of: sha256) }
    public static func id(of sha256: String) -> UUID { RecordingID.make(device: "file", item: sha256) }

    /// All parts, in memory (about 15 MB for one hour), so that a file with a problem in its middle leaves no half recording.
    public func parts(of url: URL) throws -> [SoundPart] {
        guard seconds <= Self.longest else { throw SoundFile.Problem.tooLong }
        guard try SoundFile.hash(url) == sha256 else { throw SoundFile.Problem.changed }
        guard let file = try? AVAudioFile(forReading: url), let converter = SoundConverter(from: file.processingFormat),
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 65_536) else { throw SoundFile.Problem.notReadable }
        var all: [SoundPart] = [], samples = 0
        let writer = try SoundPartWriter(recording: id) { part in
            var part = part
            part.header.device = .init(name: device)
            part.header.original = .init(name: name, sha256: sha256)
            part.header.sound = .init(packetSamples: OpusVoiceEncoder.packetSamples)
            part.header.timeFrom = timeFrom
            all.append(part)
        }
        func time() -> SoundTime { SoundTime(wall: start.addingTimeInterval(Double(samples) / Double(OpusDecoder.sampleRate))) }
        // The length of some MP3 files is wrong in both directions, so only the end of the sound counts.
        while true {
            do { try file.read(into: buffer) } catch {
                if file.framePosition >= file.length { break }
                throw SoundFile.Problem.notReadable
            }
            guard buffer.frameLength > 0 else { break }
            let sound = converter.convert(buffer)
            guard !sound.isEmpty else {
                if buffer.frameLength > 8_192 { throw SoundFile.Problem.notReadable }
                continue
            }
            guard Double(samples) < Self.longest * Double(OpusDecoder.sampleRate) else { throw SoundFile.Problem.tooLong }
            try writer.add(SoundBuffer(samples: sound, start: time(), inputRate: file.processingFormat.sampleRate, latency: 0))
            samples += sound.count
        }
        guard samples > 0 else { throw SoundFile.Problem.noSound }
        try writer.end(.complete, at: time())
        return all
    }
}
#endif
