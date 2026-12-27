import Crypto
import Foundation

/// When a sample was heard: the time of day, and a clock that nobody can set. `uptime` can be compared only between times
/// with one `clockID`, which is new at each start of the app.
public struct SoundTime: Codable, Equatable, Sendable {
    public var wall: Date
    public var uptime: TimeInterval
    public var clockID: UUID

    public init(wall: Date, uptime: TimeInterval, clockID: UUID) { (self.wall, self.uptime, self.clockID) = (wall, uptime, clockID) }

    public func adding(_ seconds: TimeInterval) -> SoundTime { SoundTime(wall: wall.addingTimeInterval(seconds), uptime: uptime + seconds, clockID: clockID) }

    /// A change of the time of day in between does not count, when that can be known.
    public func seconds(since other: SoundTime) -> TimeInterval {
        clockID == other.clockID ? uptime - other.uptime : wall.timeIntervalSince(other.wall)
    }
}

/// A few seconds of a recording that a microphone of the iPhone makes, as one file. The file holds its own hash, so a
/// damaged one shows itself. The last part of a recording has no sound: it says why the recording ended, and its number is
/// the number of the parts before it.
///
/// The file: "CWPART1" and a line end, the length of the header (4 bytes, big-endian), the header as JSON, the packets
/// (`OpusPacketStream`), and the SHA-256 of all bytes before it.
public struct SoundPart: Equatable, Sendable {
    /// Why sound is missing before this part.
    public enum Gap: String, Codable, Sendable { case notConnected, interrupted, lost }
    public enum End: String, Codable, Sendable { case person, pauseTooLong, noSpace, failed, appEnded }
    public enum Problem: Error { case damaged }

    public struct Header: Codable, Equatable, Sendable {
        public var version = 1
        public var recording: UUID
        /// From 0.
        public var number: Int
        /// The time of the first sample. iOS says how long the way from the microphone takes; that is `latency`, and it is not
        /// taken off here.
        public var start: SoundTime
        /// At 16 kHz. The packets can hold a little more, because a packet has a fixed length.
        public var samples: Int
        /// What the microphone gave, before the change to 16 kHz.
        public var inputRate: Double
        public var latency: Double
        public var gapBefore: Gap?
        public var end: End?

        public init(recording: UUID, number: Int, start: SoundTime, samples: Int, inputRate: Double, latency: Double, gapBefore: Gap? = nil, end: End? = nil) {
            (self.recording, self.number, self.start, self.samples) = (recording, number, start, samples)
            (self.inputRate, self.latency, self.gapBefore, self.end) = (inputRate, latency, gapBefore, end)
        }

        public var seconds: TimeInterval { Double(samples) / Double(OpusDecoder.sampleRate) }
    }

    public var header: Header
    public var packets: [Data]

    public init(header: Header, packets: [Data]) { (self.header, self.packets) = (header, packets) }

    /// The decoder goes from part to part.
    public func samples(_ decoder: LiveOpusStream) -> [Float] { Array(decoder.decode(packets).prefix(header.samples)) }

    private static let magic = Data("CWPART1\n".utf8), hashBytes = 32

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys // the same part gives the same bytes
        let head = try encoder.encode(header)
        var data = Self.magic
        withUnsafeBytes(of: UInt32(head.count).bigEndian) { data.append(contentsOf: $0) }
        data += head
        data += try OpusPacketStream.encode(packets)
        return data + Data(SHA256.hash(data: data))
    }

    public init(decoding file: Data) throws {
        let file = Data(file) // its places begin at 0
        let start = Self.magic.count + 4
        guard file.count >= start + Self.hashBytes, file.starts(with: Self.magic) else { throw Problem.damaged }
        let body = file.dropLast(Self.hashBytes)
        guard Data(SHA256.hash(data: body)) == file.suffix(Self.hashBytes) else { throw Problem.damaged }
        let length = file[Self.magic.count..<start].reduce(0) { $0 << 8 | Int($1) }
        guard length <= body.count - start, let header = try? JSONDecoder().decode(Header.self, from: file[start..<start + length]),
              let packets = try? OpusPacketStream.decode(Data(body[(start + length)...])),
              header.number >= 0, header.samples >= 0, header.samples <= packets.count * OpusVoiceEncoder.packetSamples else { throw Problem.damaged }
        (self.header, self.packets) = (header, packets)
    }
}
