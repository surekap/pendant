import AVFoundation
import Foundation
import XCTest
@testable import PendantKit

/// Made-up sound files.
enum MadeUpFile {
    static func write(_ url: URL, seconds: Double, rate: Double = 44_100, channels: AVAudioChannelCount = 2, m4a: Bool = false, hertz: Float = 440) throws {
        var settings: [String: Any] = [AVSampleRateKey: rate, AVNumberOfChannelsKey: channels, AVFormatIDKey: m4a ? kAudioFormatMPEG4AAC : kAudioFormatLinearPCM]
        if !m4a { settings.merge([AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false]) { $1 } }
        let file = try AVAudioFile(forWriting: url, settings: settings)
        let count = Int(seconds * rate), buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(count)))
        buffer.frameLength = AVAudioFrameCount(count)
        let data = try XCTUnwrap(buffer.floatChannelData)
        for channel in 0..<Int(channels) { for at in 0..<count { data[channel][at] = 0.3 * sin(2 * .pi * hertz * Float(at) / Float(rate)) } }
        try file.write(from: buffer)
    }

    /// A chunk before the sound of a WAV.
    static func add(_ name: String, _ body: Data, to url: URL) throws {
        var data = try Data(contentsOf: url), chunk = Data(name.utf8)
        withUnsafeBytes(of: UInt32(body.count).littleEndian) { chunk.append(contentsOf: $0) }
        data.insert(contentsOf: chunk + body + Data(count: body.count % 2), at: 12)
        withUnsafeBytes(of: UInt32(data.count - 8).littleEndian) { data.replaceSubrange(4..<8, with: $0) }
        try data.write(to: url)
    }
}

final class SoundFileTests: XCTestCase {
    private var root = URL(fileURLWithPath: "/")
    private let india = TimeZone(identifier: "Asia/Kolkata")!
    private let now = Date(timeIntervalSince1970: 1_798_400_000) // 27 December 2026

    override func setUpWithError() throws { root = try PageFixtures.makeRoot("SoundFile") }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func file(_ name: String, rate: Double = 44_100, m4a: Bool = false) throws -> URL {
        let url = root.appendingPathComponent(name)
        // The writer of Apple chooses the format by the ending, and does not know ".WAV".
        let new = url.deletingPathExtension().appendingPathExtension(url.pathExtension.lowercased())
        try MadeUpFile.write(new, seconds: 1, rate: rate, m4a: m4a)
        if new != url { try FileManager.default.moveItem(at: new, to: url) }
        return url
    }
    private func at(_ text: String) -> Date? { ISO8601DateFormatter().date(from: text) }

    func testTheTimeInAName() {
        let names: [(String, String?)] = [
            ("2026-12-20 10:30:05.m4a", "2026-12-20T10:30:05+05:30"), ("2026-12-20_10-30-05.mp3", "2026-12-20T10:30:05+05:30"),
            ("REC_20261220_103005.wav", "2026-12-20T10:30:05+05:30"), ("Talk 2026-12-20 at 9.05.wav", "2026-12-20T09:05:00+05:30"),
            ("Audio 2026-12-20 at 9.05.07 PM.m4a", "2026-12-20T21:05:07+05:30"), ("2026-12-20 12.05 AM.m4a", "2026-12-20T00:05:00+05:30"),
            ("20261220103005.WAV", "2026-12-20T10:30:05+05:30"), ("1798000000.WAV", "2026-12-23T04:26:40Z"),
            // Not a day and a time, not possible, or in the future: a person must say it.
            ("2026-12-20.m4a", nil), ("12-20 Talk.m4a", nil), ("2026-13-20 10-30-05.m4a", nil), ("2026-02-30 10-30-05.m4a", nil),
            ("2026-12-20 25-30-05.m4a", nil), ("2027-12-20 10-30-05.m4a", nil), ("Budget 1798000000 x.m4a", nil), ("9912345678.WAV", nil),
            ("120261220_1030055.wav", nil), ("Talk.m4a", nil),
            // The number of a recording, or the first word of a title.
            ("REC_20261220_001.wav", nil), ("20261220_002.mp3", nil), ("2026-12-20-003.m4a", nil), ("2026-12-20 101 Main Street.m4a", nil),
            ("2026-12-20 12345.m4a", nil), ("20261220 100 questions.m4a", nil), ("2026-12-20 1234 Budget.m4a", nil), ("REC_20261220_0001.wav", nil),
            ("REC_20261220_000012.wav", nil), ("20261220_103005-0001.wav", nil),
            // Another zone than the one of this Mac.
            ("2026-12-20T10:30:05Z.m4a", "2026-12-20T10:30:05Z"), ("2026-12-20 10-30-05 UTC.wav", "2026-12-20T10:30:05Z"),
            ("2026-12-20T10-30-05+0100.wav", "2026-12-20T10:30:05+01:00"), ("2026-12-20T10-30-05.123Z.wav", "2026-12-20T10:30:05Z"),
            ("2026-12-20T10-30-05-0500.wav", nil), ("2026-12-20 10-30-05 GMT+5.wav", nil),
        ]
        for (name, text) in names { XCTAssertEqual(SoundFile.start(inName: name, zone: india, now: now), text.flatMap(at), name) }
    }

    func testTheFactsOfAFile() async throws {
        let url = try file("Talk.m4a", m4a: true), facts = try await SoundFile.look(at: url, zone: india, now: now)
        XCTAssertEqual(facts.name, "Talk.m4a")
        XCTAssertEqual(facts.seconds, 1, accuracy: 0.1)
        XCTAssertNil(facts.start, "the date in an M4A can be the time of an export")
        XCTAssertFalse(facts.isPlaud)
        XCTAssertEqual(facts.sha256, PendantPageLedger.sha256Hex(try Data(contentsOf: url)))
    }

    func testAFileOfAPlaudRecorder() async throws {
        let url = try file("1798000000.WAV", rate: 16_000)
        try MadeUpFile.add("pad ", Data("....SN:0000000000".utf8) + Data(count: 400), to: url)
        let facts = try await SoundFile.look(at: url, zone: india, now: now)
        XCTAssertTrue(facts.isPlaud)
        XCTAssertEqual(facts.start, Date(timeIntervalSince1970: 1_798_000_000))
        XCTAssertEqual(facts.seconds, 1, accuracy: 0.01)
        let named = try await SoundFile.look(at: file("Plaud note.wav"), zone: india, now: now)
        XCTAssertTrue(named.isPlaud)
    }

    func testTheRecordingTimeInAWAV() async throws {
        let url = try file("Talk.wav")
        try MadeUpFile.add("bext", Data(count: 320) + Data("2026-12-2010:30:05".utf8) + Data(count: 264), to: url)
        let facts = try await SoundFile.look(at: url, zone: india, now: now)
        XCTAssertEqual(facts.start, at("2026-12-20T10:30:05+05:30"))
    }

    func testFilesThatAreNoSound() async throws {
        let empty = root.appendingPathComponent("empty.m4a"), text = root.appendingPathComponent("text.wav")
        try Data().write(to: empty)
        try Data(repeating: 65, count: 5_000).write(to: text)
        for url in [empty, text, root.appendingPathComponent("missing.wav"), root] {
            do { _ = try await SoundFile.look(at: url, zone: india, now: now); XCTFail(url.lastPathComponent) } catch {}
        }
    }
}
