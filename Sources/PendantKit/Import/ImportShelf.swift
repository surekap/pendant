#if canImport(AVFoundation)
import Domain
import Foundation

/// The imported files on the iPhone, until the Mac has them: `plans/<recording>.json`, `originals/<recording>/<SHA-256>` and
/// `parts/<recording>/…`. The plan comes first, so an import goes on after a stop of the app.
public struct ImportShelf: Sendable {
    public let parts: SoundPartStore
    public let originals: URL
    public let outbox: RecordingOutbox
    private let planFolder: URL

    public init(folder: URL) {
        parts = SoundPartStore(folder: folder.appendingPathComponent("parts", isDirectory: true))
        originals = folder.appendingPathComponent("originals", isDirectory: true)
        planFolder = folder.appendingPathComponent("plans", isDirectory: true)
        outbox = RecordingOutbox(parts: parts, originals: originals, notes: folder.appendingPathComponent("sent", isDirectory: true))
    }

    private func planFile(_ id: UUID) -> URL { planFolder.appendingPathComponent("\(id.uuidString).json") }
    private func original(_ plan: ImportPlan) -> URL { originals.appendingPathComponent(plan.id.uuidString, isDirectory: true).appendingPathComponent(plan.sha256) }

    /// The newest first.
    public func plans() -> [ImportPlan] {
        ((try? FileManager.default.contentsOfDirectory(at: planFolder, includingPropertiesForKeys: nil)) ?? []).filter { $0.pathExtension == "json" }
            .compactMap { try? JSONDecoder().decode(ImportPlan.self, from: Data(contentsOf: $0)) }.sorted { $0.start > $1.start }
    }

    /// The same file again changes nothing. Throws for a file that cannot be used, and then nothing is on the shelf.
    /// The time and the device of the first import stay as soon as a part of it is here.
    public func add(_ url: URL, plan: ImportPlan) throws {
        let first = parts.files(of: plan.id).isEmpty ? nil : plans().first { $0.id == plan.id }
        let plan = first ?? plan, sound = try plan.parts(of: url)
        do {
            try begin(url, plan: plan)
            try write(sound, of: plan.id)
        } catch {
            // The person knows that it failed and still has the file. Something that was here before stays.
            if first == nil { try? remove(plan.id) }
            throw error
        }
    }

    /// All parts are here. Before that, nothing of it goes to the Mac.
    public func isReady(_ id: UUID) -> Bool { parts.files(of: id).last.flatMap { parts.part(in: $0, of: id) }?.header.end != nil }

    /// What must not go to the Mac: imports that are not complete, and those that are being removed.
    public func notReady() -> Set<UUID> {
        let fm = FileManager.default
        let here = [parts.folder, originals].flatMap { (try? fm.contentsOfDirectory(atPath: $0.path)) ?? [] }.compactMap(UUID.init(uuidString:))
        return Set(here).subtracting(plans().map(\.id).filter(isReady))
    }

    /// An older version of the app can have written other bytes for the same sound. Complete parts stay as they are, because
    /// the Mac can have them. Others never went out, and the file is here, so they are made again.
    private func write(_ sound: [SoundPart], of id: UUID) throws {
        if isReady(id) { return }
        try parts.delete(id)
        for part in sound { try parts.save(part) } // the end comes last
    }

    /// The plan and the copy of the file.
    func begin(_ url: URL, plan: ImportPlan) throws {
        let fm = FileManager.default, disk = DiskFlush.disk, copy = original(plan), home = copy.deletingLastPathComponent()
        try fm.createDirectory(at: planFolder, withIntermediateDirectories: true)
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        try JSONEncoder().encode(plan).write(to: planFile(plan.id), options: .atomic)
        try disk.handOver(planFile(plan.id))
        try disk.handOver(planFolder)
        if (try? SoundFile.hash(copy)) != plan.sha256 {
            // The outbox looks only at names that are a hash.
            let new = home.appendingPathComponent(".new.\(url.pathExtension)")
            try? fm.removeItem(at: new)
            try fm.copyItem(at: url, to: new)
            guard try SoundFile.hash(new) == plan.sha256 else { throw SoundFile.Problem.changed }
            try disk.handOver(new)
            guard rename(new.path, copy.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        }
        try disk.handOver(originals)
        try disk.writeOut(home)
    }

    /// At the start of the app. Gives back the imports that cannot go on: the person must share the file again.
    public func finish() -> [ImportPlan] {
        // A removal that a stop of the app cut off.
        for file in (try? FileManager.default.contentsOfDirectory(at: planFolder, includingPropertiesForKeys: nil)) ?? [] where file.pathExtension == "removed" {
            if let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent) { try? remove(id) }
        }
        return plans().filter { plan in
            guard !isReady(plan.id) else { return false }
            do {
                // The reader of iOS can need the ending of the name.
                let named = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).\((plan.name as NSString).pathExtension)")
                defer { try? FileManager.default.removeItem(at: named) }
                try FileManager.default.copyItem(at: original(plan), to: named)
                try write(plan.parts(of: named), of: plan.id)
                return false
            } catch { return true }
        }
    }

    /// The Mac has every byte of these, checked, and shows them in its library. So the copies here can go. Gives back which.
    /// `shown`: what the library on this iPhone has. Before that, the row of the copy is the only one that the person sees.
    public func removeCopies(_ states: [RecordingState], shown: Set<UUID>) async throws -> [UUID] {
        var removed: [UUID] = []
        for plan in plans() {
            guard shown.contains(plan.id), let state = states.first(where: { $0.id == plan.id }), try await outbox.mayDeleteCopy(of: plan.id, state: state) else { continue }
            try remove(plan.id)
            removed.append(plan.id)
        }
        return removed
    }

    /// Only the copy of the app. The plan gets another name first and goes last: after a stop of the app, `finish` goes on.
    public func remove(_ id: UUID) throws {
        let fm = FileManager.default, home = originals.appendingPathComponent(id.uuidString), old = planFolder.appendingPathComponent("\(id.uuidString).removed")
        if fm.fileExists(atPath: planFile(id).path), rename(planFile(id).path, old.path) != 0 { throw CocoaError(.fileWriteUnknown) }
        try parts.delete(id)
        if fm.fileExists(atPath: home.path) { try fm.removeItem(at: home) }
        if fm.fileExists(atPath: old.path) { try fm.removeItem(at: old) }
    }
}
#endif
