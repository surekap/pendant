import COpus
import Foundation
@testable import PendantKit

extension PendantPageIngestor {
    /// Names the pages with the connected ID. Not in the app, where leaving out the ID store would make duplicates.
    init(rootURL: URL) throws { try self.init(rootURL: rootURL, idStore: nil) }
}

/// Builders for the page-level tests: temporary folders, real Opus packets, and raw flash pages.
enum PageFixtures {
    static func makeRoot(_ name: String = "PageFixtures") throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    /// One real Opus packet per frame size (in samples at 16 kHz).
    static func encodedPackets(frameSizes: [Int]) throws -> [Data] {
        var error: Int32 = 0
        guard let encoder = opus_encoder_create(16_000, 1, OPUS_APPLICATION_AUDIO, &error) else { throw NSError(domain: "PageFixtures", code: Int(error)) }
        defer { opus_encoder_destroy(encoder) }
        return try frameSizes.enumerated().map { frame, size in
            let input = (0..<size).map { Float(sin(Double($0 + frame * 7) * .pi * 2 / 32)) * 0.5 }
            var output = Array(repeating: UInt8.zero, count: OpusDecoder.maximumPacketBytes)
            let length = opus_encode_float(encoder, input, Int32(size), &output, Int32(output.count))
            guard length > 0 else { throw NSError(domain: "PageFixtures", code: Int(length)) }
            return Data(output.prefix(Int(length)))
        }
    }

    /// A raw flash page with a timestamp (and optionally a boot uptime) and one chunk holding `opus`.
    static func flashPage(timestamp: UInt64?, bootUptime: UInt64? = nil, opus: Data) -> Data {
        func varint(_ value: UInt64, _ data: inout Data) {
            var v = value
            while v >= 0x80 { data.append(UInt8(v & 0x7F) | 0x80); v >>= 7 }
            data.append(UInt8(v))
        }
        var audio = Data()
        varint(4 << 3 | 2, &audio); varint(UInt64(opus.count), &audio); audio.append(opus)
        varint(10 << 3, &audio); varint(1, &audio)
        varint(11 << 3, &audio); varint(1, &audio)
        var chunk = Data()
        varint(2 << 3 | 2, &chunk); varint(UInt64(audio.count), &chunk); chunk.append(audio)
        var page = Data()
        if let timestamp { varint(1 << 3, &page); varint(timestamp, &page) }
        if let bootUptime { varint(2 << 3, &page); varint(bootUptime, &page) }
        varint(3 << 3 | 2, &page); varint(UInt64(chunk.count), &page); page.append(chunk)
        return page
    }

    /// A page with a timestamp and no audio at all: what the pendant writes now and then while idle.
    static func silentPage(timestamp: UInt64) -> Data {
        var page = Data()
        var v = timestamp
        page.append(1 << 3)
        while v >= 0x80 { page.append(UInt8(v & 0x7F) | 0x80); v >>= 7 }
        page.append(UInt8(v))
        return page
    }
}
