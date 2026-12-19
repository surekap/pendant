import Foundation

/// What the pendant reports about itself in a `DeviceStatus` message.
public struct PendantDeviceStatus: Equatable, Sendable {
    public enum Recording: Equatable, Sendable {
        case notRecording
        /// Capturing audio now.
        case recording
        /// Armed and waiting for speech.
        case listening
    }

    /// Capture-page capacity and free pages, when the pendant reported its storage.
    public let totalPages: Int?
    public let freePages: Int?
    public let recording: Recording?
    public let oldestFlashPage: Int?
    public let newestFlashPage: Int?

    /// A complete range requires both endpoints and an exact inclusive count.
    var storedRange: ClosedRange<Int>? {
        guard let oldestFlashPage, let newestFlashPage, oldestFlashPage >= 0,
              newestFlashPage <= Int(Int32.max), oldestFlashPage <= newestFlashPage,
              newestFlashPage - oldestFlashPage + 1 == usedPages else { return nil }
        return oldestFlashPage...newestFlashPage
    }

    /// The pages the pendant holds: from the oldest one, as many as are in use. The newest index is the last of them
    /// (USB) or one higher (Bluetooth, see `LivePageWindow.plan`). Any other number means that nobody knows.
    var heldPages: ClosedRange<Int>? {
        let limit = Int(Int32.max)
        guard let oldestFlashPage, let newestFlashPage, let usedPages, (1...limit).contains(usedPages),
              (0...limit).contains(oldestFlashPage), oldestFlashPage + usedPages - 1 <= limit else { return nil }
        let last = oldestFlashPage + usedPages - 1
        guard newestFlashPage == last || newestFlashPage == last + 1 else { return nil }
        return oldestFlashPage...last
    }

    public init(totalPages: Int? = nil, freePages: Int? = nil, recording: Recording? = nil,
                oldestFlashPage: Int? = nil, newestFlashPage: Int? = nil) {
        self.totalPages = totalPages
        self.freePages = freePages
        self.recording = recording
        self.oldestFlashPage = oldestFlashPage
        self.newestFlashPage = newestFlashPage
    }

    public var usedPages: Int? {
        guard let totalPages, let freePages, totalPages >= freePages else { return nil }
        return totalPages - freePages
    }
}

/// Reads the `DeviceStatus` (field 5) out of a reassembled `PendantAllMsg`. It only reads.
public enum PendantDeviceStatusParser {
    public static func decode(from pendantAllMessage: Data) -> PendantDeviceStatus? {
        let limit = PendantWire.maximumPayloadBytes
        var reader = ProtobufReader(pendantAllMessage)
        do {
            while !reader.isAtEnd {
                let key = try reader.readVarint()
                let wireType = UInt8(key & 7)
                if key >> 3 == 5, wireType == 2 {
                    return try decodeStatus(reader.readBytes(maximum: limit), limit: limit)
                }
                try reader.skip(wireType: wireType, maximumLength: limit)
            }
        } catch {}
        return nil
    }

    private static func decodeStatus(_ data: Data, limit: Int) throws -> PendantDeviceStatus {
        var reader = ProtobufReader(data)
        var storage: (total: Int?, free: Int, oldest: Int?, newest: Int?)?
        var recording: PendantDeviceStatus.Recording?
        while !reader.isAtEnd {
            let key = try reader.readVarint()
            let wireType = UInt8(key & 7)
            switch (key >> 3, wireType) {
            case (5, 2): storage = try decodeStorage(reader.readBytes(maximum: limit), limit: limit)
            case (7, 2): recording = try decodeRecording(reader.readBytes(maximum: limit), limit: limit)
            default: try reader.skip(wireType: wireType, maximumLength: limit)
            }
        }
        return PendantDeviceStatus(totalPages: storage?.total, freePages: storage.map(\.free), recording: recording,
                                   oldestFlashPage: storage?.oldest, newestFlashPage: storage?.newest)
    }

    /// protobuf3 leaves zero off the wire: an absent free-page count means 0 (full), but an
    /// absent total means the pendant did not say, so nothing is reported.
    private static func decodeStorage(_ data: Data, limit: Int) throws -> (total: Int?, free: Int, oldest: Int?, newest: Int?)? {
        var reader = ProtobufReader(data)
        var free: UInt64?
        var total: UInt64?
        var oldest, newest: Int?
        while !reader.isAtEnd {
            let key = try reader.readVarint()
            let wireType = UInt8(key & 7)
            switch (key >> 3, wireType) {
            case (1, 0):
                guard oldest == nil, let value = Int32(exactly: try reader.readVarint()) else { return nil }
                oldest = Int(value)
            case (2, 0):
                guard newest == nil, let value = Int32(exactly: try reader.readVarint()) else { return nil }
                newest = Int(value)
            case (4, 0):
                guard free == nil else { return nil }
                free = try reader.readVarint()
            case (5, 0):
                guard total == nil else { return nil }
                total = try reader.readVarint()
            default: try reader.skip(wireType: wireType, maximumLength: limit)
            }
        }
        guard let total, total > 0, total <= UInt64(Int32.max), (free ?? 0) <= total else { return nil }
        return (Int(total), Int(free ?? 0), oldest, newest)
    }

    private static func decodeRecording(_ data: Data, limit: Int) throws -> PendantDeviceStatus.Recording? {
        var reader = ProtobufReader(data)
        var state: UInt64 = 0
        while !reader.isAtEnd {
            let key = try reader.readVarint()
            let wireType = UInt8(key & 7)
            if key >> 3 == 1, wireType == 0 { state = try reader.readVarint() } else { try reader.skip(wireType: wireType, maximumLength: limit) }
        }
        switch state {
        case 0: return .notRecording
        case 1: return .recording
        case 2: return .listening
        default: return nil
        }
    }
}
