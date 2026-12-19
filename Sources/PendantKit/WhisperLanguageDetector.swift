import Foundation

/// Picks the spoken language of a long recording. whisper.cpp's own "auto" looks only at the first 30
/// seconds, and a pendant recording often starts with noise or a few words, so it can call a Swedish
/// conversation English and then write the whole thing as English. This listens to the loudest stretches
/// across the recording instead, and the caller passes the answer to whisper with `-l`.
public enum WhisperLanguageDetector {
    public struct Detection: Equatable, Sendable {
        public let code: String
        public let probability: Double

        public init(code: String, probability: Double) {
            self.code = code
            self.probability = probability
        }
    }

    /// Reads "auto-detected language: sv (p = 0.918846)" from whisper's output.
    public static func parseDetection(_ output: String) -> Detection? {
        guard let regex = try? NSRegularExpression(pattern: #"auto-detected language:\s*([a-z]{2,3})\s*\(p\s*=\s*([0-9.]+)\)"#),
              let match = regex.matches(in: output, range: NSRange(output.startIndex..., in: output)).last,
              let code = Range(match.range(at: 1), in: output), let probability = Range(match.range(at: 2), in: output),
              let value = Double(output[probability]) else { return nil }
        return Detection(code: String(output[code]), probability: value)
    }

    /// The language to give whisper, or nil to leave it on "auto". Any language whisper knows counts, but the
    /// answer has to be confident: a vague one is no better than whisper's own guess.
    public static func choose(from detection: Detection?, minimumProbability: Double = 0.6) -> String? {
        guard let detection, detection.probability >= minimumProbability else { return nil }
        return detection.code
    }

    /// Writes a short WAV made of the loudest `blocks` stretches of `wavURL` (16-bit mono PCM), in time order.
    /// Speech is louder than silence and room noise, so this is mostly speech. A recording with `blocks * 2` whole
    /// blocks or more gives `blocks` of them. A shorter one gives half of its whole blocks, and at least one, because
    /// whisper's own detection listens only to the first 30 seconds and a short clip can start with quiet.
    /// Returns false when there is no whole block or the audio is silent.
    @discardableResult
    public static func writeSpeechSample(from wavURL: URL, to outputURL: URL, blockSeconds: Int = 5, blocks: Int = 6) throws -> Bool {
        let file = try Data(contentsOf: wavURL, options: .mappedIfSafe)
        guard let layout = pcm16Layout(of: file), layout.sampleRate > 0 else { return false }
        let samplesPerBlock = layout.sampleRate * blockSeconds
        let blockCount = layout.sampleCount / samplesPerBlock
        guard blockCount >= 1 else { return false }
        let wanted = blockCount >= blocks * 2 ? blocks : max(1, blockCount / 2)

        var energies: [(energy: Double, index: Int)] = []
        file.withUnsafeBytes { raw in
            let samples = raw.baseAddress!.advanced(by: layout.dataOffset).assumingMemoryBound(to: Int16.self)
            for block in 0..<blockCount {
                var sum = 0.0
                let start = block * samplesPerBlock
                for i in start..<(start + samplesPerBlock) {
                    let value = Double(Int16(littleEndian: samples[i]))
                    sum += value * value
                }
                energies.append((sum / Double(samplesPerBlock), block))
            }
        }
        let loudest = energies.sorted { $0.energy > $1.energy }.prefix(wanted)
        guard let top = loudest.first, top.energy > 100 else { return false } // below ~10 on a 32768 scale: silence
        let picked = loudest.map(\.index).sorted()

        var pcm = Data()
        for block in picked {
            let start = layout.dataOffset + block * samplesPerBlock * 2
            pcm.append(file[start..<(start + samplesPerBlock * 2)])
        }
        try wavFile(pcm16: pcm, sampleRate: layout.sampleRate).write(to: outputURL, options: .atomic)
        return true
    }

    /// Runs whisper's language detection over a sample. Loads the model, so it takes a second or two.
    public static func detect(executableURL: URL, modelURL: URL, sampleURL: URL, timeout: TimeInterval = 120) throws -> Detection? {
        let output = try FoundationLocalTranscriptionProcessRunner().run(
            executableURL: executableURL,
            arguments: ["-m", modelURL.path, "-f", sampleURL.path, "-dl"],
            timeout: timeout,
            maximumOutputBytes: 1_048_576,
            isCancelled: { false }
        )
        return parseDetection(String(decoding: output.stderr, as: UTF8.self) + String(decoding: output.stdout, as: UTF8.self))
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
