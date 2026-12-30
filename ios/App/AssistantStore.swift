import Foundation
import PendantKit

extension Storage {
    static let assistant = notes.appendingPathComponent("assistant", isDirectory: true)
}

/// The sessions with the assistant: one file for each. A closed session also has a part for the Mac, which never changes.
struct AssistantStore: Sendable {
    let folder: URL
    /// What goes to the Mac.
    let parts: SoundPartStore

    init(folder: URL = Storage.assistant) {
        self.folder = folder
        parts = SoundPartStore(folder: folder.appendingPathComponent("parts", isDirectory: true))
    }

    private func file(_ id: UUID) -> URL { folder.appendingPathComponent("\(id.uuidString).json") }

    /// The newest first. A file that cannot be read stays where it is.
    func all() -> [AssistantSession] {
        ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []).filter { $0.pathExtension == "json" }
            .compactMap { try? JSONDecoder().decode(AssistantSession.self, from: Data(contentsOf: $0)) }.sorted { $0.start > $1.start }
    }

    func save(_ session: AssistantSession) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONEncoder().encode(session).write(to: file(session.id), options: .atomic)
    }

    func isClosed(_ id: UUID) -> Bool { !parts.files(of: id).isEmpty }

    func close(_ session: AssistantSession) throws {
        guard !isClosed(session.id), let part = session.part() else { return }
        try parts.save(part)
    }

    /// First what goes to the Mac: after a crash between the two, the person still sees the session and can delete it.
    func delete(_ id: UUID) throws {
        try parts.delete(id)
        if FileManager.default.fileExists(atPath: file(id).path) { try FileManager.default.removeItem(at: file(id)) }
    }
}
