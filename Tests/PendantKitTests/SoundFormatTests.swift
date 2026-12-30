import COpus
import Crypto
import Foundation
import XCTest
@testable import PendantKit

/// The common format of all devices. The files of version 1 on an iPhone are the only copy of a recording.
final class SoundFormatTests: XCTestCase {
    private let id = UUID(uuidString: "6B1D0B0A-7F5B-4E0B-9B43-0F0E5C1E2A11")!

    /// Written by hand, as the app before the new fields wrote it.
    private func file(header: String, packets: [Data]) throws -> Data {
        var data = Data("CWPART1\n".utf8)
        let head = Data(header.utf8)
        withUnsafeBytes(of: UInt32(head.count).bigEndian) { data.append(contentsOf: $0) }
        data += head
        data += try OpusPacketStream.encode(packets)
        return data + Data(SHA256.hash(data: data))
    }
    /// 60 ms each.
    private func longPackets(_ count: Int) throws -> [Data] {
        var code: Int32 = 0, output = [UInt8](repeating: 0, count: 1_275)
        let encoder = try XCTUnwrap(opus_encoder_create(16_000, 1, OPUS_APPLICATION_VOIP, &code))
        defer { opus_encoder_destroy(encoder) }
        return (0..<count).map { Data(output.prefix(Int(opus_encode_float(encoder, MadeUpSound.sine(960, from: $0 * 960), 960, &output, 1_275)))) }
    }
    private var start: String { #""start":{"clockID":"0F0E5C1E-7F5B-4E0B-9B43-6B1D0B0A2A11","uptime":5000.5,"wall":820454400}"# }

    func testAPartOfVersion1IsAGlassesRecordingAndKeepsItsBytes() throws {
        let packets = try MadeUpSound.part(of: id).packets
        let sound = try file(header: #"{"gapBefore":"interrupted","inputRate":16000,"latency":0.5,"number":3,"recording":"\#(id)","samples":1600,\#(start),"version":1}"#, packets: packets)
        let part = try SoundPart(decoding: sound)
        XCTAssertEqual(part.header.number, 3)
        XCTAssertEqual(part.header.gapBefore, .interrupted)
        XCTAssertEqual(part.header.start.uptime, 5000.5)
        XCTAssertNil(part.header.device)
        XCTAssertEqual(part.header.deviceName, "Glasses")
        XCTAssertEqual(part.header.kind, .single)
        XCTAssertTrue(part.isReadable)
        XCTAssertEqual(try part.encoded(), sound)

        let end = try file(header: #"{"end":"pauseTooLong","inputRate":16000,"latency":0.5,"number":4,"recording":"\#(id)","samples":0,\#(start),"version":1}"#, packets: [])
        XCTAssertEqual(try SoundPart(decoding: end).header.end, .pauseTooLong)
        XCTAssertEqual(try SoundPart(decoding: end).encoded(), end)
    }

    func testAllNewFieldsComeBack() throws {
        var part = try MadeUpSound.part(of: id)
        part.header.device = .init(name: "Plaud", id: "a1")
        part.header.kind = .continuous
        part.header.marks = [Date(timeIntervalSinceReferenceDate: 10)]
        part.header.original = .init(name: "Talk.m4a", sha256: String(repeating: "a", count: 64))
        part.header.sound = .init(codec: "opus", rate: 16_000, channels: 1, packetSamples: 320)
        part.header.timeFrom = .deviceClock
        let back = try SoundPart(decoding: part.encoded())
        XCTAssertEqual(back.header.version, 2)
        XCTAssertEqual(back.header.device, part.header.device)
        XCTAssertEqual(back.header.deviceName, "Plaud")
        XCTAssertEqual(back.header.kind, .continuous)
        XCTAssertEqual(back.header.marks, part.header.marks)
        XCTAssertEqual(back.header.original, part.header.original)
        XCTAssertEqual(back.header.sound, part.header.sound)
        XCTAssertEqual(back.header.timeFrom, .deviceClock)
    }

    func testAnUnknownReasonDoesNotMakeAPartDamaged() throws {
        let sound = try file(header: #"{"gapBefore":"batteryChanged","inputRate":16000,"later":{"a":1},"latency":0,"number":0,"recording":"\#(id)","samples":0,\#(start),"end":"lidClosed","kind":"loop","timeFrom":"radio","version":9}"#, packets: [])
        let part = try SoundPart(decoding: sound)
        XCTAssertEqual(part.header.gapBefore, SoundPart.Gap(rawValue: "batteryChanged"))
        XCTAssertEqual(part.header.end, SoundPart.End(rawValue: "lidClosed"))
        XCTAssertEqual(part.header.timeFrom, SoundPart.TimeSource(rawValue: "radio"))
    }

    func testTheRunningClockIsOptional() throws {
        var part = try MadeUpSound.part(of: id)
        part.header.start = SoundTime(wall: Date(timeIntervalSinceReferenceDate: 100))
        let back = try SoundPart(decoding: part.encoded())
        XCTAssertNil(back.header.start.uptime)
        XCTAssertEqual(back.header.start.adding(3).seconds(since: back.header.start), 3, accuracy: 0.001)
        // Two times without a clock are not on the same clock.
        XCTAssertEqual(SoundTime(wall: Date(timeIntervalSinceReferenceDate: 160)).seconds(since: MadeUpSound.time(0)),
                       Date(timeIntervalSinceReferenceDate: 160).timeIntervalSince(MadeUpSound.time(0).wall), accuracy: 0.001)
    }

    func testPacketsLongerThan20MillisecondsWork() throws {
        let long = try longPackets(5) // 4,800 samples
        var part = SoundPart(header: .init(recording: id, number: 0, start: MadeUpSound.time(0), samples: 4_700, inputRate: 16_000, latency: 0), packets: long)
        XCTAssertThrowsError(try SoundPart(decoding: part.encoded()), "without the length of a packet, 20 ms is the most")
        part.header.sound = .init(codec: "opus", rate: 16_000, channels: 1, packetSamples: 960)
        let back = try SoundPart(decoding: part.encoded())
        XCTAssertEqual(back.samples(try LiveOpusStream()).count, 4_700)
        part.header.samples = 4_801
        XCTAssertThrowsError(try SoundPart(decoding: part.encoded()))
        part.header.samples = 10
        part.header.sound?.packetSamples = 10_000_000 // no Opus packet is that long
        XCTAssertThrowsError(try SoundPart(decoding: part.encoded()))
    }

    func testABadPacketDoesNotChangeTheLength() throws {
        var packets = try longPackets(5)
        packets[4] = Data()
        var part = SoundPart(header: .init(recording: id, number: 0, start: MadeUpSound.time(0), samples: 4_800, inputRate: 16_000, latency: 0), packets: packets)
        part.header.sound = .init(codec: "opus", rate: 16_000, channels: 1, packetSamples: 960)
        XCTAssertEqual(part.samples(try LiveOpusStream()).count, 4_800)
    }

    func testAnotherCodecIsKeptButNotReadable() throws {
        var part = SoundPart(header: .init(recording: id, number: 0, start: MadeUpSound.time(0), samples: 1_024, inputRate: 16_000, latency: 0), packets: [Data([1, 2, 3])])
        part.header.sound = .init(codec: "aac", rate: 44_100, channels: 2, packetSamples: 1_024)
        let back = try SoundPart(decoding: part.encoded())
        XCTAssertEqual(back.packets, part.packets)
        XCTAssertFalse(back.isReadable)
    }

    func testTheSameItemGivesTheSameRecording() {
        let one = RecordingID.make(device: "recorder-1", item: "1790000000")
        XCTAssertEqual(one, RecordingID.make(device: "recorder-1", item: "1790000000"))
        XCTAssertEqual(one, UUID(uuidString: "1C075A81-D99F-86C4-91F5-EE2A45299F9B"), "this value must never change")
        XCTAssertNotEqual(one, RecordingID.make(device: "recorder-2", item: "1790000000"))
        XCTAssertNotEqual(one, RecordingID.make(device: "recorder-1", item: "1790000001"))
        XCTAssertNotEqual(RecordingID.make(device: "ab", item: "c"), RecordingID.make(device: "a", item: "bc"))
    }
}
