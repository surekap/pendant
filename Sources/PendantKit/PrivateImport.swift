import Domain
import Foundation

/// Whose audio each encounter of an import takes, so that the audio of a private recording stays private. A cut, another
/// gap setting and late pages all come through here, because the import makes and changes the recordings.
public struct PrivateImport: Sendable {
    /// Those that take the audio of another recording come before the change of that recording. After its change, nothing
    /// says any more that the audio was private.
    public let sessions: [PendantLibraryExportedSession]
    private let sources: [String: Set<UUID>]
    private var blocked: Set<UUID> = []

    init(_ sessions: [PendantLibraryExportedSession], sources: [String: Set<UUID>], targets: [String: UUID]) {
        var rest = sessions, ordered: [PendantLibraryExportedSession] = []
        while !rest.isEmpty {
            // The next one is one whose recording gives nothing to those that are left.
            let next = rest.firstIndex { session in
                guard let target = targets[session.archiveID] else { return true }
                return !rest.contains { sources[$0.archiveID]?.contains(target) == true }
            } ?? 0
            ordered.append(rest.remove(at: next))
        }
        self.sessions = ordered
        self.sources = sources
    }

    /// The other recordings whose audio goes into this encounter now.
    public func sources(of session: PendantLibraryExportedSession) -> Set<UUID> { sources[session.archiveID] ?? [] }

    /// This encounter could not be saved. A private recording that has its audio must stay as it is until it can.
    public mutating func failed(_ session: PendantLibraryExportedSession, in library: [LibraryRecording]) {
        let given = sources(of: session)
        blocked.formUnion(library.filter { given.contains($0.id) && $0.isPrivate }.map(\.id))
    }

    public func mayChange(_ id: UUID) -> Bool { !blocked.contains(id) }
}

extension PendantVaultSessionPipeline {
    /// `library` is the library before the import. `startedAt` as in `target(in:startedAt:)`.
    public func privateImport(of sessions: [PendantLibraryExportedSession], into library: [LibraryRecording],
                              startedAt: (PendantLibraryExportedSession) -> Date?) -> PrivateImport {
        var targets: [String: UUID] = [:], changing: [PendantLibraryExportedSession] = []
        for session in sessions {
            switch session.target(in: library, startedAt: startedAt(session)) {
            case .existing(let recording, _) where recording.mediaRelativePath != session.mediaRelativePath:
                targets[session.archiveID] = recording.id
                changing.append(session)
            case .new: changing.append(session)
            default: break
            }
        }
        // Most imports change nothing, or only add to one recording.
        guard !changing.isEmpty else { return PrivateImport(sessions, sources: [:], targets: [:]) }
        let map = pageMap()
        var holds: [UUID: Set<String>] = [:], certain: [UUID: Set<String>] = [:]
        for recording in library where recording.mediaRelativePath != nil {
            guard case .pendant = recording.source else { continue }
            // When it is not certain, every page that can be one of its own counts: a mark too much does no harm.
            let found = map.pages(of: recording)
            certain[recording.id] = Set((found.known ?? []).map(\.key))
            let pages = switch found {
            case .exact(let pages): pages
            case .matched(let pages, let possible): pages + possible
            case .uncertain(let possible): possible
            }
            holds[recording.id] = Set(pages.filter { $0.samples > 0 }.map(\.key))
        }
        var sources: [String: Set<UUID>] = [:]
        for session in changing {
            let target = targets[session.archiveID], new = session.pageKeys.subtracting(target.flatMap { certain[$0] } ?? [])
            sources[session.archiveID] = Set(holds.filter { $0.key != target && !$0.value.isDisjoint(with: new) }.map(\.key))
        }
        return PrivateImport(sessions, sources: sources, targets: targets)
    }
}
