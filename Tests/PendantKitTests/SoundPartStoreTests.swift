import Foundation
import XCTest
@testable import PendantKit

final class SoundPartStoreTests: XCTestCase {
    private var folder = URL(fileURLWithPath: "/")
    private var store = SoundPartStore(folder: URL(fileURLWithPath: "/"))
    private let id = UUID()

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("sound-parts-\(UUID().uuidString)", isDirectory: true)
        store = SoundPartStore(folder: folder)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private func files(_ id: UUID) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: folder.appendingPathComponent(id.uuidString), includingPropertiesForKeys: nil).sorted { $0.path < $1.path }
    }

    func testASavedPartIsReadBack() throws {
        let part = try MadeUpSound.part(of: id)
        try store.save(part)
        XCTAssertEqual(try store.parts(of: id), [part])
        XCTAssertEqual(try files(id).map(\.lastPathComponent), ["00000000.part"])
    }

    func testASecondDifferentPartIsRefusedAndTheFirstStays() throws {
        let first = try MadeUpSound.part(of: id)
        try store.save(first)
        XCTAssertThrowsError(try store.save(MadeUpSound.part(of: id, at: 9)))
        XCTAssertEqual(try store.parts(of: id), [first])
        XCTAssertEqual(try files(id).count, 1)
    }

    func testTheSamePartAgainIsNoError() throws {
        let part = try MadeUpSound.part(of: id)
        try store.save(part)
        XCTAssertNoThrow(try store.save(part))
    }

    func testAFlushThatFailsIsAnError() throws {
        struct Full: Error {}
        let bad = SoundPartStore(folder: folder, flush: DiskFlush(handOver: { _ in }, writeOut: { _ in throw Full() }))
        XCTAssertThrowsError(try bad.save(MadeUpSound.part(of: id)))
    }

    func testADamagedPartIsLeftOutAndCounted() throws {
        for number in 0..<3 { try store.save(MadeUpSound.part(number, of: id, at: Double(number))) }
        var bytes = try Data(contentsOf: files(id)[1])
        bytes[bytes.count / 2] ^= 1
        try bytes.write(to: files(id)[1])
        XCTAssertEqual(try store.parts(of: id).map(\.header.number), [0, 2])
        XCTAssertEqual(store.recordings().first?.damaged, 1)
        XCTAssertEqual(store.recordings().first?.audio ?? 0, 0.2, accuracy: 0.001)
        XCTAssertEqual(try files(id).count, 3, "a damaged file is not deleted")
    }

    func testAnOpenRecordingIsClosedOneTime() throws {
        let running = UUID()
        try store.save(MadeUpSound.part(0, of: id))
        try store.save(MadeUpSound.part(1, of: id, at: 1))
        try store.save(MadeUpSound.part(0, of: running, at: 60))
        XCTAssertEqual(store.recordings().map(\.isClosed), [false, false])
        try store.closeOpenRecordings(except: running)
        try store.closeOpenRecordings(except: running)
        XCTAssertEqual(store.recordings().map(\.id), [running, id], "the newest is first")
        XCTAssertEqual(store.recordings().map(\.isClosed), [false, true])
        XCTAssertEqual(try files(id).count, 3)
        let end = try SoundPart(decoding: Data(contentsOf: files(id)[2])).header
        XCTAssertEqual(end.end, .appEnded)
        XCTAssertEqual(end.number, 2)
        XCTAssertEqual(end.start.seconds(since: MadeUpSound.time(1.1)), 0, accuracy: 0.001)
    }

    /// The last file is damaged, so its number is in use.
    func testClosingDoesNotCollideWithADamagedLastPart() throws {
        for number in 0..<2 { try store.save(MadeUpSound.part(number, of: id, at: Double(number))) }
        try Data("bad".utf8).write(to: files(id)[1])
        try store.closeOpenRecordings()
        XCTAssertEqual(store.recordings().first?.isClosed, true)
        XCTAssertEqual(try files(id).count, 3)
    }

    func testAHalfWrittenFileIsIgnored() throws {
        try store.save(MadeUpSound.part(of: id))
        try Data("CWPART1".utf8).write(to: folder.appendingPathComponent(id.uuidString).appendingPathComponent(".00000001.new"))
        XCTAssertEqual(store.recordings().first?.damaged, 0)
        XCTAssertNoThrow(try store.save(MadeUpSound.part(1, of: id, at: 1)))
        XCTAssertEqual(try store.parts(of: id).count, 2)
    }

    func testARecordingWithoutSoundIsNotShown() throws {
        try store.save(MadeUpSound.part(0, of: id, end: .person))
        XCTAssertEqual(store.recordings(), [])
        XCTAssertEqual(SoundPartStore(folder: folder.appendingPathComponent("nothing")).recordings(), [])
    }

    func testDeletingRemovesAllAndASecondOneStays() throws {
        let other = UUID()
        try store.save(MadeUpSound.part(of: id))
        try store.save(MadeUpSound.part(of: other))
        try store.delete(id)
        XCTAssertEqual(store.recordings().map(\.id), [other])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [other.uuidString])
        XCTAssertNoThrow(try store.delete(id))
    }

    /// The app ended between the new name and the removal.
    func testAHalfDeletedRecordingIsRemovedLater() throws {
        try store.save(MadeUpSound.part(of: id))
        try FileManager.default.moveItem(at: folder.appendingPathComponent(id.uuidString), to: folder.appendingPathComponent(".deleted-\(id.uuidString)"))
        XCTAssertEqual(store.recordings(), [])
        try store.closeOpenRecordings()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
    }

    func testTheWAVHasAllSamplesInOrder() throws {
        let encoder = try OpusVoiceEncoder()
        var expected: [Data] = []
        for number in 0..<3 {
            let count = number == 1 ? 500 : 1_600 // 500 samples are not whole packets
            let sound = MadeUpSound.sine(count, from: number * 1_600) + Array(repeating: 0, count: (320 - count % 320) % 320)
            let packets = try stride(from: 0, to: sound.count, by: 320).map { try encoder.encode(Array(sound[$0..<$0 + 320])) }
            expected += packets
            try store.save(SoundPart(header: .init(recording: id, number: number, start: MadeUpSound.time(Double(number)), samples: count, inputRate: 16_000, latency: 0), packets: packets))
        }
        try store.save(MadeUpSound.part(3, of: id, at: 3, end: .person))
        let wav = try store.export(id, to: folder.appendingPathComponent("out"), name: "one.wav")
        let samples = try Data(contentsOf: wav).dropFirst(44)
        XCTAssertEqual(samples.count, (1_600 + 500 + 1_600) * 2)
        let decoded = try LiveOpusStream().decode(expected)
        let wanted = decoded[..<2_100] + decoded[2_240...]
        XCTAssertEqual(Data(samples), wanted.reduce(into: Data()) { data, value in withUnsafeBytes(of: WAVWriter.pcm16Value(value).littleEndian) { data.append(contentsOf: $0) } })
    }

    func testTheExportOfNothingIsAnError() {
        XCTAssertThrowsError(try store.export(id, to: folder, name: "one.wav"))
    }

    func testTheTimesHaveTheGap() throws {
        try store.save(MadeUpSound.part(0, of: id))
        try store.save(MadeUpSound.part(1, of: id, at: 60, gap: .interrupted))
        let one = try XCTUnwrap(store.recordings().first)
        XCTAssertEqual(one.start, MadeUpSound.time(0).wall)
        XCTAssertEqual(one.end.timeIntervalSince(one.start), 60.1, accuracy: 0.001)
        XCTAssertEqual(one.audio, 0.2, accuracy: 0.001)
    }

    // MARK: Reading a few files at a time

    func testTheFilesComeInOrderAndADamagedOneIsNil() throws {
        for number in 0..<3 { try store.save(MadeUpSound.part(number, of: id, at: Double(number) * 0.1)) }
        try store.save(MadeUpSound.part(3, of: id, end: .person))
        let files = store.files(of: id)
        XCTAssertEqual(files.map(\.lastPathComponent), ["00000000.part", "00000001.part", "00000002.part", "00000003.part"])
        try Data("x".utf8).write(to: files[1])
        XCTAssertEqual(files.map { store.part(in: $0, of: id)?.header.number }, [0, nil, 2, 3])
        XCTAssertNil(store.part(in: files[0], of: UUID()), "of another recording")
        XCTAssertEqual(store.files(of: UUID()), [])
    }

    /// The place in the sound without pauses, and the clock of each part.
    func testTheAnchorsHaveTheClockAfterAPauseAndNoDamagedPart() throws {
        try store.save(MadeUpSound.part(0, of: id))
        try store.save(MadeUpSound.part(1, of: id, at: 0.1))
        try store.save(MadeUpSound.part(2, of: id, at: 60, gap: .interrupted))
        try store.save(MadeUpSound.part(3, of: id, end: .person))
        XCTAssertEqual(store.anchors(of: id).map(\.wallTime), [0, 0.1, 60].map { MadeUpSound.time($0).wall })
        XCTAssertEqual(store.anchors(of: id).map(\.audioOffset), [0, 0.1, 0.2])
        try Data("x".utf8).write(to: store.files(of: id)[1])
        XCTAssertEqual(store.anchors(of: id).map(\.audioOffset), [0, 0.1])
    }
}
