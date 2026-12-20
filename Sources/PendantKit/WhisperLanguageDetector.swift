import Foundation

/// Reads whisper.cpp's answers to "which language is this?" (`-dl`), and the WAV files it listens to. Its own "auto" looks
/// only at the first 30 seconds, so `LocalTranscriptionEngine.transcribeByLanguage` asks for every part of a recording.
public enum WhisperLanguageDetector {
    public struct Detection: Equatable, Sendable {
        public let code: String
        public let probability: Double

        public init(code: String, probability: Double) {
            self.code = code
            self.probability = probability
        }
    }

    /// Reads every "auto-detected language: sv (p = 0.918846)" in whisper's output: one for each file, in their order.
    public static func parseDetections(_ output: String) -> [Detection] {
        guard let regex = try? NSRegularExpression(pattern: #"auto-detected language:\s*([a-z]{2,3})\s*\(p\s*=\s*([0-9.]+)\)"#) else { return [] }
        return regex.matches(in: output, range: NSRange(output.startIndex..., in: output)).compactMap { match in
            guard let code = Range(match.range(at: 1), in: output), let probability = Range(match.range(at: 2), in: output),
                  let value = Double(output[probability]) else { return nil }
            return Detection(code: String(output[code]), probability: value)
        }
    }

    public static func parseDetection(_ output: String) -> Detection? { parseDetections(output).last }

    /// The language to give whisper, or nil to leave it on "auto". Any language whisper knows counts, but the
    /// answer has to be confident: a vague one is no better than whisper's own guess.
    public static func choose(from detection: Detection?, minimumProbability: Double = 0.6) -> String? {
        guard let detection, detection.probability >= minimumProbability else { return nil }
        return detection.code
    }

    // MARK: WAV

    struct PCM16Layout { let dataOffset: Int; let sampleCount: Int; let sampleRate: Int }

    static func pcm16Layout(of file: Data) -> PCM16Layout? {
        func u32(_ at: Int) -> Int { Int(file[at]) | Int(file[at + 1]) << 8 | Int(file[at + 2]) << 16 | Int(file[at + 3]) << 24 }
        func u16(_ at: Int) -> Int { Int(file[at]) | Int(file[at + 1]) << 8 }
        guard file.count > 44, file.prefix(4).elementsEqual("RIFF".utf8), file[8..<12].elementsEqual("WAVE".utf8) else { return nil }
        var offset = 12
        var sampleRate = 0, channels = 0, bits = 0
        while offset + 8 <= file.count {
            let id = String(decoding: file[offset..<(offset + 4)], as: UTF8.self)
            let size = u32(offset + 4)
            if id == "fmt ", offset + 24 <= file.count {
                channels = u16(offset + 10); sampleRate = u32(offset + 12); bits = u16(offset + 22)
            } else if id == "data" {
                guard channels == 1, bits == 16 else { return nil }
                let available = min(size, file.count - (offset + 8))
                return PCM16Layout(dataOffset: offset + 8, sampleCount: available / 2, sampleRate: sampleRate)
            }
            offset += 8 + size + (size & 1)
        }
        return nil
    }

    public static func wavFile(pcm16: Data, sampleRate: Int) -> Data {
        wavHeader(byteCount: pcm16.count, sampleRate: sampleRate) + pcm16
    }

    /// The 44-byte header of a mono 16-bit PCM WAV with `byteCount` bytes of samples.
    static func wavHeader(byteCount: Int, sampleRate: Int) -> Data {
        func le32(_ v: Int) -> Data { Data([UInt8(v & 255), UInt8(v >> 8 & 255), UInt8(v >> 16 & 255), UInt8(v >> 24 & 255)]) }
        func le16(_ v: Int) -> Data { Data([UInt8(v & 255), UInt8(v >> 8 & 255)]) }
        var data = Data("RIFF".utf8)
        data += le32(36 + byteCount) + Data("WAVEfmt ".utf8) + le32(16) + le16(1) + le16(1)
        data += le32(sampleRate) + le32(sampleRate * 2) + le16(2) + le16(16)
        data += Data("data".utf8) + le32(byteCount)
        return data
    }
}
