import Crypto
import Foundation

/// The ID of a recording that came from the memory of a device or from a file. The same item always gives the same ID, so a
/// second read, or a read by the other app, makes no second recording. Never change this: the IDs are in libraries.
public enum RecordingID {
    public static func make(device: String, item: String) -> UUID {
        let device = Data(device.utf8)
        let hash = SHA256.hash(data: Data("chinwaggle-recording\n\(device.count)\n".utf8) + device + Data(item.utf8))
        var bytes = Array(hash.prefix(16))
        bytes[6] = bytes[6] & 0x0F | 0x80 // version 8: made by an own rule
        bytes[8] = bytes[8] & 0x3F | 0x80
        return bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }
}

/// The name of one item in a bundle for `/v1/recordings`. One item has exactly one name.
public enum InboxName: Hashable, Sendable {
    /// `<recording>/<number>`: a `SoundPart`, with the bytes that the device code made.
    case part(recording: UUID, number: Int)
    /// `<recording>/original/<SHA-256 of the whole>/<piece>-<pieces>`: a piece of the data that the parts were made from.
    case piece(recording: UUID, original: String, index: Int, count: Int)

    /// Of an original. A bundle has at most 4 MiB.
    public static let pieceBytes = 1 << 20
    /// 5 seconds each: more than 50 days. It keeps the lists of missing numbers short.
    static let maximumNumber = 1_000_000

    public var recording: UUID {
        switch self { case .part(let id, _), .piece(let id, _, _, _): id }
    }

    public var text: String {
        switch self {
        case .part(let id, let number): "\(id.uuidString)/\(number)"
        case .piece(let id, let original, let index, let count): "\(id.uuidString)/original/\(original)/\(index)-\(count)"
        }
    }

    /// Nil for a name that breaks the rules.
    public init?(_ text: String) {
        let parts = text.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard let id = parts.first.flatMap(UUID.init(uuidString:)) else { return nil }
        let name: InboxName
        if parts.count == 2, let number = Int(parts[1]), (0...Self.maximumNumber).contains(number) {
            name = .part(recording: id, number: number)
        } else if parts.count == 4, parts[1] == "original", Self.isHash(parts[2]) {
            let numbers = parts[3].split(separator: "-", omittingEmptySubsequences: false).compactMap { Int($0) }
            guard numbers.count == 2, (1...Self.maximumNumber).contains(numbers[1]), (0..<numbers[1]).contains(numbers[0]) else { return nil }
            name = .piece(recording: id, original: parts[2], index: numbers[0], count: numbers[1])
        } else { return nil }
        guard name.text == text else { return nil } // no leading zeros, no small letters
        self = name
    }

    static func isHash(_ text: String) -> Bool { text.utf8.count == 64 && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } }
}
