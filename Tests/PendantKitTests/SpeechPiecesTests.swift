import Foundation
import XCTest
@testable import PendantKit

final class SpeechPiecesTests: XCTestCase {
    /// Levels of 20 ms frames: (seconds, level) one after another. From 900 on it is speech, with its syllables: 80 ms
    /// loud, 40 ms at a tenth. Below that it is steady.
    private func levels(_ parts: [(TimeInterval, Float)]) -> [Float] {
        parts.flatMap { seconds, level in
            (0..<Int((seconds / SpeechPieces.frame).rounded())).map { level < 900 || $0 % 6 < 4 ? level : level / 10 }
        }
    }

    private func pieces(_ parts: [(TimeInterval, Float)], from start: TimeInterval = 0) -> [SpeechPiece] {
        SpeechPieces.cut(levels: levels(parts), from: start)
    }

    private func assertCovers(_ pieces: [SpeechPiece], _ range: ClosedRange<TimeInterval>, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(pieces.first?.start ?? -1, range.lowerBound, accuracy: 0.001, file: file, line: line)
        XCTAssertEqual(pieces.last?.end ?? -1, range.upperBound, accuracy: 0.001, file: file, line: line)
        for (a, b) in zip(pieces, pieces.dropFirst()) { XCTAssertEqual(a.end, b.start, accuracy: 0.001, "no hole and no overlap", file: file, line: line) }
        for piece in pieces { XCTAssertLessThanOrEqual(piece.end - piece.start, 28.001, file: file, line: line) }
    }

    func testCutsInThePauseBetweenTwoSentences() {
        let found = pieces([(5, 1000), (0.6, 20), (4, 1000)])
        XCTAssertEqual(found.count, 2)
        assertCovers(found, 0...9.6)
        XCTAssertTrue((5.0...5.6).contains(found[0].end))
        XCTAssertEqual(found[0].speech, 5, accuracy: 0.05)
    }

    func testSkipsDigitalSilenceOnly() {
        let found = pieces([(5, 1000), (0.6, 0), (4, 1000), (3, 0)])
        XCTAssertEqual(found.count, 2)
        for (piece, range) in zip(found, [0...5, 5.6...9.6]) {
            XCTAssertEqual(piece.start, range.lowerBound, accuracy: 0.0001)
            XCTAssertEqual(piece.end, range.upperBound, accuracy: 0.0001)
        }
        XCTAssertEqual(pieces([(20, 0)]), [])
        XCTAssertEqual(pieces([]), [])
        // Room noise is not silence: it stays in a piece.
        assertCovers(pieces([(5, 1000), (60, 15), (5, 1000)]), 0...70)
    }

    /// Six English and six Hindi sentences of 1 to 2 s in turn: joined to 3 s, whisper heard one language and left the
    /// other one out. With one Hindi sentence between English ones it was even sure (0.93) of English.
    func testShortSentencesAreCheckedOneByOne() {
        let found = pieces([(1.6, 1000), (0.5, 20), (0.9, 1000), (0.5, 20), (1.8, 1000), (0.5, 20), (1.4, 1000)])
        XCTAssertEqual(found.count, 4)
        assertCovers(found, 0...7.2)
    }

    /// A word or two says little about the language. It goes with the sentence that is closest to it.
    func testAFragmentJoinsItsNearestNeighbour() {
        let found = pieces([(4, 1000), (0.32, 20), (0.6, 1000), (0.8, 20), (5, 1000)])
        XCTAssertEqual(found.count, 2)
        XCTAssertTrue((4.9...5.75).contains(found[0].end), "\(found)")
        let mirrored = pieces([(5, 1000), (0.8, 20), (0.6, 1000), (0.32, 20), (4, 1000)])
        XCTAssertEqual(mirrored.count, 2)
        XCTAssertTrue((5.0...5.8).contains(mirrored[0].end), "\(mirrored)")
    }

    func testAFragmentInTheMiddleGoesForwardWhenThePieceBeforeHasEnoughSpeech() {
        let found = pieces([(4, 1000), (0.5, 0), (0.6, 1000), (0.5, 0), (4, 1000)])
        XCTAssertEqual(found.map { ($0.start * 10).rounded() / 10 }, [0, 4.5])
    }

    func testFragmentsAreNotJoinedPast12Seconds() {
        let found = pieces((0..<40).flatMap { _ in [(0.6, Float(1000)), (0.5, 20)] })
        assertCovers(found, 0...44)
        XCTAssertTrue(found.allSatisfy { $0.end - $0.start <= 12.001 }, "\(found)")
    }

    func testAPieceSaysWhereItsVoicesAre() {
        let found = pieces([(0.6, 1000), (0.5, 20), (3, 1000)])
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(found[0].voices.count, 2)
        XCTAssertEqual(found[0].voices[1].lowerBound, 1.1, accuracy: 0.03)
    }

    func testSpeechWithoutAPauseIsCutAtTheQuietestPoint() {
        // 30 s without a pause: a short dip at 9 s and one at 20 s.
        let found = pieces([(9, 1000), (0.1, 20), (10.9, 1000), (0.1, 20), (9.9, 1000)])
        assertCovers(found, 0...30)
        XCTAssertEqual(found.count, 3)
        XCTAssertTrue((8.95...9.15).contains(found[0].end), "\(found)")
        XCTAssertTrue((19.95...20.15).contains(found[1].end), "\(found)")
        XCTAssertTrue(found.allSatisfy { $0.speech >= 3 && $0.speech <= 12.05 })
    }

    func testSteadySoundOfAnyLengthIsCoveredByPiecesOfAtMost28Seconds() {
        assertCovers(pieces([(300, 700)]), 0...300)
        assertCovers(pieces([(0.5, 900), (100, 30), (0.5, 900), (27, 30), (14, 900)]), 0...142)
    }

    func testSteadyNoiseHasNoSpeech() {
        XCTAssertEqual(pieces([(40, 300)]).map(\.speech).reduce(0, +), 0)
    }

    func testThePiecesOfATailAreOnTheTimeOfTheWholeFile() {
        assertCovers(pieces([(5, 1000), (0.6, 20), (4, 1000)], from: 100), 100...109.6)
    }

    func testReadsTheRangeOfAFileUpToItsLastSample() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pieces-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let wav = folder.appendingPathComponent("a.wav")
        try TestSpeech.wav([.silence(2), .tone(5, 3_000), .silence(1), .tone(4.0071, 4_000)]).write(to: wav)
        let all = try SpeechPieces.pieces(of: wav, from: 0)
        XCTAssertEqual(all.map(\.start), [2, 8])
        XCTAssertEqual(all[1].end, 12.0071, accuracy: 0.0001)
        let tail = try SpeechPieces.pieces(of: wav, from: 9)
        XCTAssertEqual(tail.map(\.start), [9])
        XCTAssertEqual(tail[0].end, 12.0071, accuracy: 0.0001)
        XCTAssertEqual(try SpeechPieces.pieces(of: wav, from: 50), [])
        try Data("not audio".utf8).write(to: wav)
        XCTAssertThrowsError(try SpeechPieces.pieces(of: wav, from: 0))
    }
}

/// Made-up speech: a tone with syllables, whose loudness says which "language" it is. Noise is a steady tone.
enum TestSpeech {
    enum Part { case silence(TimeInterval), tone(TimeInterval, Int16), noise(TimeInterval, Int16) }

    static func wav(_ parts: [Part], rate: Int = 16_000) -> Data {
        var samples: [Int16] = []
        for part in parts {
            switch part {
            case .silence(let seconds): samples += [Int16](repeating: 0, count: Int((seconds * Double(rate)).rounded()))
            case .tone(let seconds, let amplitude):
                samples += (0..<Int((seconds * Double(rate)).rounded())).map { index in
                    let level = index * 100 / rate % 12 < 8 ? amplitude : amplitude / 10
                    return index % 2 == 0 ? level : -level
                }
            case .noise(let seconds, let amplitude):
                samples += (0..<Int((seconds * Double(rate)).rounded())).map { $0 % 2 == 0 ? amplitude : -amplitude }
            }
        }
        return WhisperLanguageDetector.wavFile(pcm16: samples.withUnsafeBufferPointer { Data(buffer: $0) }, sampleRate: rate)
    }

    /// The tones of a file made by `wav`: where each is, and how loud.
    static func tones(in url: URL) throws -> [(start: TimeInterval, end: TimeInterval, amplitude: Int)] {
        let data = try Data(contentsOf: url)
        let layout = try XCTUnwrap(WhisperLanguageDetector.pcm16Layout(of: data))
        let samples = data.withUnsafeBytes { raw in
            (0..<layout.sampleCount).map { abs(Int(raw.loadUnaligned(fromByteOffset: layout.dataOffset + $0 * 2, as: Int16.self))) }
        }
        var found: [(start: TimeInterval, end: TimeInterval, amplitude: Int)] = []
        var from: Int?
        for index in 0...samples.count {
            let sounds = index < samples.count && samples[index] > 0
            if sounds, from == nil { from = index }
            if !sounds, let first = from {
                found.append((Double(first) / Double(layout.sampleRate), Double(index) / Double(layout.sampleRate), samples[first..<index].max()!))
                from = nil
            }
        }
        return found
    }
}
