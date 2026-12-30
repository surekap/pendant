import AVFoundation
import Domain
import Foundation

/// Small copies of recordings for the iPhone: AAC, mono. They are made when the iPhone asks, and are kept apart from the
/// recordings, so that nothing that looks after those ever meets them.
public actor PhoneAudioCache {
    enum Problem: Error { case notReadable }
    public static let folderName = "PhoneAudio"

    private let folder: URL
    private let maximumBytes: Int64

    public init(libraryFolder: URL, maximumBytes: Int64 = 500_000_000) {
        folder = libraryFolder.appendingPathComponent(Self.folderName, isDirectory: true)
        self.maximumBytes = maximumBytes
    }

    /// Another audio path or length gives another copy. No await inside, so the same copy is never made two times at once.
    public func copy(of source: URL, for recording: LibraryRecording) throws -> URL {
        let fm = FileManager.default
        let size = (try fm.attributesOfItem(atPath: source.path)[.size] as? NSNumber)?.int64Value ?? 0
        let name = "\(recording.id.uuidString)-\(PendantPageLedger.sha256Hex(Data("\(recording.mediaRelativePath ?? "") \(size)".utf8)).prefix(16)).m4a"
        let copy = folder.appendingPathComponent(name)
        if !fm.fileExists(atPath: copy.path) {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let new = folder.appendingPathComponent(".new-\(UUID().uuidString).m4a")
            defer { try? fm.removeItem(at: new) }
            try Self.convert(source, to: new)
            for file in files() where file.url.lastPathComponent.hasPrefix(recording.id.uuidString) { try? fm.removeItem(at: file.url) }
            try fm.moveItem(at: new, to: copy)
        }
        try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: copy.path)
        prune(keeping: copy)
        return copy
    }

    /// Removes the copies of recordings that are gone or have no audio any more.
    public func removeAll(except recordings: [LibraryRecording]) {
        let kept = Set(recordings.filter { $0.mediaRelativePath != nil }.map(\.id.uuidString))
        for file in files() where !kept.contains(String(file.url.lastPathComponent.prefix(36))) { try? FileManager.default.removeItem(at: file.url) }
    }

    private func files() -> [(url: URL, bytes: Int64, used: Date)] {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        return ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys))) ?? []).map { url in
            let values = try? url.resourceValues(forKeys: keys)
            return (url, Int64(values?.fileSize ?? 0), values?.contentModificationDate ?? .distantPast)
        }
    }

    private func prune(keeping copy: URL) {
        let all = files().sorted { $0.used < $1.used }
        var total = all.reduce(0) { $0 + $1.bytes }
        for file in all where total > maximumBytes && file.url.lastPathComponent != copy.lastPathComponent {
            if (try? FileManager.default.removeItem(at: file.url)) != nil { total -= file.bytes }
        }
    }

    static func convert(_ source: URL, to destination: URL) throws {
        let input = try AVAudioFile(forReading: source)
        let format = input.processingFormat
        guard input.length > 0, let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: format.sampleRate, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: format, to: mono),
              let read = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 65_536),
              let write = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: 65_536) else { throw Problem.notReadable }
        converter.downmix = true
        do {
            // The file is complete only when it is closed, at the end of this block.
            let output = try AVAudioFile(forWriting: destination, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: format.sampleRate, AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: format.sampleRate > 24_000 ? 64_000 : 32_000
            ], commonFormat: .pcmFormatFloat32, interleaved: false)
            while input.framePosition < input.length {
                try input.read(into: read)
                guard read.frameLength > 0 else { break }
                try converter.convert(to: write, from: read)
                try output.write(from: write)
            }
        }
        let made = try AVAudioFile(forReading: destination)
        let seconds = { (file: AVAudioFile) in Double(file.length) / file.processingFormat.sampleRate }
        guard abs(seconds(made) - seconds(input)) < 1 else { throw Problem.notReadable }
    }
}
