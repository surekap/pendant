import Domain
import Foundation

public enum CloudLimits {
    /// Of what waits in iCloud for the Mac, and for the iPhone. Together 500 MB.
    public static let toMac = 400_000_000
    public static let toPhone = 100_000_000
    static let part = 10_000_000
    static let libraryEvery: TimeInterval = 300
    /// The Mac sends no library by itself to an iPhone that was silent for so long.
    static let silence: TimeInterval = 7 * 86_400
}

/// One request of the iPhone: the same method, path and headers as over the network.
struct CloudCall: Codable, Equatable, Sendable {
    var id: UUID
    var madeAt: Date
    var method: String
    var target: String
    var headers: [String: String] = [:]
}

/// What the Mac sends: one part of an answer, or a new library that nobody asked for.
struct CloudReply: Codable, Equatable, Sendable {
    /// Nil for a library that the Mac sends by itself.
    var call: UUID?
    var madeAt: Date
    var status = 200
    var headers: [String: String] = [:]
    var part = 0
    var parts = 1
    var isPacked = false
    /// When the call reached iCloud, by the clock of iCloud.
    var landedAt: Date?
}

/// The length of the header (4 bytes, big-endian), the header as JSON, and the content.
enum CloudFrame {
    static func encode(_ header: some Encodable, _ content: Data) throws -> Data {
        let head = try PhoneLink.encoder.encode(header)
        return withUnsafeBytes(of: UInt32(head.count).bigEndian) { Data($0) } + head + content
    }

    static func decode<Header: Decodable>(_ type: Header.Type, _ data: Data) throws -> (Header, Data) {
        let length = data.prefix(4).reduce(0) { $0 << 8 | Int($1) }
        guard data.count >= 4, length <= data.count - 4,
              let header = try? PhoneLink.decoder.decode(type, from: Data(data.dropFirst(4).prefix(length))) else { throw CloudSealError.damaged }
        return (header, Data(data.dropFirst(4 + length)))
    }
}

/// Only random IDs: Apple can read the names.
enum CloudName {
    static func call(_ id: UUID) -> String { "call-\(id.uuidString)" }
    static func reply(_ id: UUID, _ part: Int) -> String { "reply-\(id.uuidString)-\(part)" }
    static func library(_ id: UUID) -> String { "library-\(id.uuidString)" }
    static func callID(_ name: String) -> UUID? { name.hasPrefix("call-") ? UUID(uuidString: String(name.dropFirst(5))) : nil }
    /// A name becomes a file name, so another one is never used.
    static func isKnown(_ name: String) -> Bool {
        let parts = name.split(separator: "-", maxSplits: 1).map(String.init)
        guard parts.count == 2, ["call", "reply", "library"].contains(parts[0]) else { return false }
        let id = parts[1].prefix(36), rest = parts[1].dropFirst(36)
        return UUID(uuidString: String(id)) != nil && (rest.isEmpty || (parts[0] == "reply" && rest.first == "-" && Int(rest.dropFirst()).map { $0 >= 0 } == true))
    }
}

enum CloudPack {
    /// Nil when it does not get smaller, or on Linux.
    static func pack(_ data: Data) -> Data? {
        #if canImport(Darwin)
        guard data.count > 1_000, let packed = try? (data as NSData).compressed(using: .lzfse), packed.length < data.count else { return nil }
        return packed as Data
        #else
        return nil
        #endif
    }

    static func unpack(_ data: Data) throws -> Data {
        #if canImport(Darwin)
        return try (data as NSData).decompressed(using: .lzfse) as Data
        #else
        throw CloudSealError.damaged
        #endif
    }
}
