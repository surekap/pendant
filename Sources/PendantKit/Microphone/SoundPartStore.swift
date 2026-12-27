import Domain
import Foundation

/// One recording of a microphone of the iPhone, as its parts tell it.
public struct SoundRecording: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let start: Date
    /// Of the last sound. The time between start and end can be longer than the sound, because of pauses.
    public let end: Date
    public let audio: TimeInterval
    /// It has its end part.
    public let isClosed: Bool
    /// Files that cannot be read.
    public let damaged: Int
}

/// The parts on the disk: one folder for each recording, one file for each part. No list is needed, because each file holds
/// its own hash. This is not the vault of the Pendant, and nothing here can free a page.
public struct SoundPartStore: Sendable {
    public enum Problem: Error { case otherPartWithThisNumber, notReadBack, noSound }

    public let folder: URL
    private let flush: DiskFlush

    public init(folder: URL) { self.init(folder: folder, flush: .disk) }
    init(folder: URL, flush: DiskFlush) { (self.folder, self.flush) = (folder, flush) }

    private static let deleted = ".deleted-"
    private func folder(_ id: UUID) -> URL { folder.appendingPathComponent(id.uuidString, isDirectory: true) }

    /// After this, the part is on the disk itself and was read back from there. A part is never replaced.
    public func save(_ part: SoundPart) throws {
        let fm = FileManager.default, home = folder(part.header.recording), bytes = try part.encoded()
        let name = String(format: "%08d", part.header.number)
        let file = home.appendingPathComponent("\(name).part"), new = home.appendingPathComponent(".\(name).new")
        if fm.fileExists(atPath: file.path) {
            guard try Data(contentsOf: file) == bytes else { throw Problem.otherPartWithThisNumber }
            return
        }
        if !fm.fileExists(atPath: home.path) {
            try fm.createDirectory(at: home, withIntermediateDirectories: true)
            try flush.handOver(folder)
        }
        try bytes.write(to: new)
        try flush.handOver(new)
        try fm.moveItem(at: new, to: file)
        do {
            try flush.writeOut(home)
            guard try Data(contentsOf: file) == bytes else { throw Problem.notReadBack }
        } catch {
            try? fm.removeItem(at: file) // it was made just now, and the caller still has the sound
            throw error
        }
    }

    /// The parts with sound, in order. Damaged ones are left out; their files stay.
    public func parts(of id: UUID) throws -> [SoundPart] { read(id).parts.filter { $0.header.end == nil } }

    /// The newest first.
    public func recordings() -> [SoundRecording] {
        ids().compactMap { id in
            let (all, damaged, _) = read(id)
            let sound = all.map(\.header).filter { $0.end == nil && $0.samples > 0 }
            guard let first = sound.first, let last = sound.last else { return nil }
            return SoundRecording(id: id, start: first.start.wall, end: first.start.adding(last.start.seconds(since: first.start) + last.seconds).wall,
                                  audio: sound.reduce(0) { $0 + $1.seconds }, isClosed: all.contains { $0.header.end != nil }, damaged: damaged)
        }.sorted { $0.start > $1.start }
    }

    /// The app ended during these recordings. Call it at the start of the app. It also finishes deletions.
    public func closeOpenRecordings(except running: UUID? = nil) throws {
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasPrefix(Self.deleted) {
            try fm.removeItem(at: folder.appendingPathComponent(name))
        }
        for id in ids() where id != running {
            let (all, _, next) = read(id)
            guard let last = all.last?.header, !all.contains(where: { $0.header.end != nil }) else { continue }
            try save(SoundPart(header: .init(recording: id, number: next, start: last.start.adding(last.seconds), samples: 0, inputRate: last.inputRate, latency: last.latency, end: .appEnded), packets: []))
        }
    }

    /// First a new name, so that a crash leaves no half recording in the list.
    public func delete(_ id: UUID) throws {
        let fm = FileManager.default, old = folder(id)
        guard fm.fileExists(atPath: old.path) else { return }
        let new = folder.appendingPathComponent(Self.deleted + id.uuidString, isDirectory: true)
        try fm.moveItem(at: old, to: new)
        try fm.removeItem(at: new)
    }

    /// Bytes of the file that `export` makes.
    public static func exportBytes(_ audio: TimeInterval) -> Int64 { Int64(audio * Double(OpusDecoder.sampleRate) * 2) + 44 }

    /// A WAV file with all sound, without the pauses.
    public func export(_ id: UUID, to folder: URL, name: String) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(name)
        try Self.write(try parts(of: id), to: file)
        return file
    }

    /// A WAV file with the sound of these parts.
    public static func write(_ parts: [SoundPart], to file: URL) throws {
        guard parts.contains(where: { $0.header.samples > 0 }) else { throw Problem.noSound }
        let new = file.deletingLastPathComponent().appendingPathComponent(".\(file.lastPathComponent).new")
        let writer = try StreamingWAVWriter(url: new, totalSamples: parts.reduce(0) { $0 + $1.header.samples })
        do {
            let decoder = try LiveOpusStream()
            for part in parts { try writer.append(samples: part.samples(decoder)) }
            _ = try writer.finish()
        } catch {
            writer.abandon()
            try? FileManager.default.removeItem(at: new)
            throw error
        }
        try? FileManager.default.removeItem(at: file) // an older export with this name
        try FileManager.default.moveItem(at: new, to: file)
    }

    // MARK: A few files at a time, for long recordings

    /// In order, also the damaged ones and the end part. After the end of a recording they do not change.
    public func files(of id: UUID) -> [URL] {
        let home = folder(id)
        return ((try? FileManager.default.contentsOfDirectory(atPath: home.path)) ?? []).filter { !$0.hasPrefix(".") && $0.hasSuffix(".part") }.sorted().map(home.appendingPathComponent)
    }

    /// Nil when it is damaged.
    public func part(in file: URL, of id: UUID) -> SoundPart? {
        guard let data = try? Data(contentsOf: file), let part = try? SoundPart(decoding: data), part.header.recording == id else { return nil }
        return part
    }

    /// Where each part is in the exported sound, and its clock.
    public func anchors(of id: UUID) -> [ClockAnchor] { Self.anchors(files(of: id).compactMap { part(in: $0, of: id) }) }

    public static func anchors(_ parts: [SoundPart]) -> [ClockAnchor] {
        var samples = 0
        return parts.filter { $0.header.samples > 0 }.map { part in
            defer { samples += part.header.samples }
            return ClockAnchor(audioOffset: Double(samples) / Double(OpusDecoder.sampleRate), wallTime: part.header.start.wall)
        }
    }

    private func ids() -> [UUID] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).compactMap(UUID.init(uuidString:)) }

    /// `next` is the first number that no file has, also no damaged one.
    private func read(_ id: UUID) -> (parts: [SoundPart], damaged: Int, next: Int) {
        let files = files(of: id)
        var parts: [SoundPart] = [], damaged = 0
        for file in files { if let part = part(in: file, of: id) { parts.append(part) } else { damaged += 1 } }
        return (parts, damaged, (files.last.flatMap { Int($0.deletingPathExtension().lastPathComponent) } ?? -1) + 1)
    }
}
