import Crypto
import Foundation

/// When a sample was heard: the time of day, and a clock that nobody can set, when the device has one. `uptime` can be
/// compared only between times with one `clockID`, which is new at each start of the app.
public struct SoundTime: Codable, Equatable, Sendable {
    public var wall: Date
    public var uptime: TimeInterval?
    public var clockID: UUID?

    public init(wall: Date, uptime: TimeInterval? = nil, clockID: UUID? = nil) { (self.wall, self.uptime, self.clockID) = (wall, uptime, clockID) }

    public func adding(_ seconds: TimeInterval) -> SoundTime { SoundTime(wall: wall.addingTimeInterval(seconds), uptime: uptime.map { $0 + seconds }, clockID: clockID) }

    /// A change of the time of day in between does not count, when that can be known.
    public func seconds(since other: SoundTime) -> TimeInterval {
        if let clockID, clockID == other.clockID, let uptime, let before = other.uptime { return uptime - before }
        return wall.timeIntervalSince(other.wall)
    }
}

/// Free text with known values. A value from a newer app stays as it is, and does not make a part damaged.
public protocol FreeText: RawRepresentable, Codable, Hashable, Sendable where RawValue == String { init(rawValue: String) }

/// A few seconds of a recording, as one file: the common format of all devices. The file holds its own hash, so a damaged one
/// shows itself. The last part of a recording has no sound: it says why the recording ended, and its number is the number of
/// the parts before it. A `continuous` recording can go on after an end.
///
/// An app that sends a part on sends the bytes that it got. It must not decode and encode it: fields that it does not know
/// would be lost.
///
/// The file: "CWPART1" and a line end, the length of the header (4 bytes, big-endian), the header as JSON, the packets
/// (`OpusPacketStream`), and the SHA-256 of all bytes before it.
public struct SoundPart: Equatable, Sendable {
    /// Why sound is missing before this part.
    public struct Gap: FreeText {
        public static let notConnected = Gap(rawValue: "notConnected"), interrupted = Gap(rawValue: "interrupted"), lost = Gap(rawValue: "lost")
        public let rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }
    }
    public struct End: FreeText {
        public static let person = End(rawValue: "person"), pauseTooLong = End(rawValue: "pauseTooLong"), noSpace = End(rawValue: "noSpace")
        public static let failed = End(rawValue: "failed"), appEnded = End(rawValue: "appEnded")
        /// The end of a file, or of an item in the memory of a device.
        public static let complete = End(rawValue: "complete")
        public let rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }
    }
    public struct Kind: FreeText {
        /// One recording, such as a note.
        public static let single = Kind(rawValue: "single")
        /// A stream that the pipeline cuts at long silences.
        public static let continuous = Kind(rawValue: "continuous")
        public let rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }
    }
    /// Where the time of a part comes from.
    public struct TimeSource: FreeText {
        public static let deviceClock = TimeSource(rawValue: "deviceClock"), phoneClock = TimeSource(rawValue: "phoneClock")
        /// The file says it, in its name or its data.
        public static let file = TimeSource(rawValue: "file")
        public static let person = TimeSource(rawValue: "person"), estimate = TimeSource(rawValue: "estimate")
        public let rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }
    }
    public struct Device: Codable, Equatable, Sendable {
        /// For the tag: "Pendant", "Glasses", "Plaud". Nobody may decide by it.
        public var name: String
        public var id: String?
        public init(name: String, id: String? = nil) { (self.name, self.id) = (name, id) }
    }
    /// The data that this part was made from.
    public struct Original: Codable, Equatable, Sendable {
        public var name: String
        public var sha256: String
        public init(name: String, sha256: String) { (self.name, self.sha256) = (name, sha256) }
    }
    /// How the packets are stored.
    public struct Sound: Codable, Equatable, Sendable {
        public static let opus = "opus"
        public var codec: String
        public var rate: Int
        public var channels: Int
        /// The most sound in one packet, in samples at 16 kHz: 320 are 20 ms.
        public var packetSamples: Int
        public init(codec: String = Sound.opus, rate: Int = OpusDecoder.sampleRate, channels: Int = OpusDecoder.channels, packetSamples: Int) {
            (self.codec, self.rate, self.channels, self.packetSamples) = (codec, rate, channels, packetSamples)
        }
    }
    /// A session with the assistant of the iPhone, as text.
    public struct SessionText: Codable, Equatable, Sendable {
        public struct Line: Codable, Equatable, Sendable {
            public var isQuestion: Bool
            public var text: String
            public var at: Date
            public init(isQuestion: Bool, text: String, at: Date) { (self.isQuestion, self.text, self.at) = (isQuestion, text, at) }
        }
        public var title: String
        /// Who answered: "ChatGPT", "Claude".
        public var service: String
        public var lines: [Line]
        public init(title: String, service: String, lines: [Line]) { (self.title, self.service, self.lines) = (title, service, lines) }
    }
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

        // From here on, new in version 2. All of them are optional.
        /// Nil: the glasses, which had this format before it had devices.
        public var device: Device?
        public var kind: Kind {
            get { givenKind ?? .single }
            set { givenKind = newValue }
        }
        private var givenKind: Kind?
        /// Times that the person marked on the device.
        public var marks: [Date]?
        public var original: Original?
        /// Nil: Opus, 16 kHz, mono, packets of 20 ms.
        public var sound: Sound?
        /// Nil: not said. In version 1 it is the clock of the iPhone.
        public var timeFrom: TimeSource?
        /// Questions and answers instead of sound. The part has no sound and an end, and it is the only one.
        public var session: SessionText?

        private enum CodingKeys: String, CodingKey {
            case version, recording, number, start, samples, inputRate, latency, gapBefore, end, device, marks, original, sound, timeFrom, session
            case givenKind = "kind"
        }

        public init(recording: UUID, number: Int, start: SoundTime, samples: Int, inputRate: Double, latency: Double, gapBefore: Gap? = nil, end: End? = nil) {
            (self.recording, self.number, self.start, self.samples) = (recording, number, start, samples)
            (self.inputRate, self.latency, self.gapBefore, self.end) = (inputRate, latency, gapBefore, end)
        }

        public var deviceName: String { device.map(\.name) ?? "Glasses" }
        var packetSamples: Int { sound?.packetSamples ?? OpusVoiceEncoder.packetSamples }
        fileprivate var needsVersion2: Bool { device != nil || givenKind != nil || marks != nil || original != nil || sound != nil || timeFrom != nil || session != nil || start.uptime == nil }

        public var seconds: TimeInterval { Double(samples) / Double(OpusDecoder.sampleRate) }
    }

    public var header: Header
    public var packets: [Data]

    public init(header: Header, packets: [Data]) { (self.header, self.packets) = (header, packets) }

    /// False for a codec that this app does not know. The part is good, and a newer app can read it.
    public var isReadable: Bool { header.sound.map { $0.codec == Sound.opus } ?? true }

    /// Always `header.samples` of them, also with a packet that is bad. The decoder goes from part to part.
    public func samples(_ decoder: LiveOpusStream) -> [Float] {
        let sound = isReadable ? decoder.decode(packets).prefix(header.samples) : []
        return sound + Array(repeating: 0, count: max(0, header.samples - sound.count))
    }

    /// One second. The longest packet of Opus has 120 ms; other codecs can have more.
    private static let longestPacket = 16_000
    private static let magic = Data("CWPART1\n".utf8), hashBytes = 32

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys // the same part gives the same bytes
        var header = header
        if header.needsVersion2 { header.version = max(2, header.version) }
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
              header.number >= 0, header.samples >= 0, (1...Self.longestPacket).contains(header.packetSamples),
              header.samples <= packets.count * header.packetSamples else { throw Problem.damaged }
        (self.header, self.packets) = (header, packets)
    }
}
