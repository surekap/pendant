import Domain
import Foundation

/// Everything an import depends on. When it is the same as after the last good import, the next one would find
/// nothing, so it is left out. Any difference starts one: a stored page, the gap, a cut or a join, a deleted page, or
/// a recording that came, went, or got other audio.
public struct ImportInputs: Equatable, Sendable {
    /// Also without a change, an import runs after this time: it removes deleted pages that became a day old.
    public static let validSeconds: TimeInterval = 86_400

    private struct Row: Hashable { let id: UUID; let path: String?; let key: String? }
    private let vaultChanges: Int
    private let gap: UInt64
    private let boundaries: ConversationBoundaries
    private let deleted: DeletedEncounterRegistry
    private let rows: Set<Row>

    /// `vaultChanges` is `PendantLibraryPages.vaultChangeCount` from before the import, so that a page that arrives
    /// while it runs starts another one.
    public init(_ pages: PendantLibraryPages, vaultChanges: Int) {
        self.vaultChanges = vaultChanges
        gap = pages.encounterGapMilliseconds
        boundaries = pages.boundaries
        deleted = pages.deleted
        rows = Set(pages.library.map { Row(id: $0.id, path: $0.mediaRelativePath, key: $0.pendantEncounterKey) })
    }
}
