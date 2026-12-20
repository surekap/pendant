import Foundation

/// One action at a time, such as a cut or a merge. An action that ends clears only its own mark: it can end long after
/// it has let go, when the next one is running already.
public struct ExclusiveAction: Equatable, Sendable {
    private var owner: UUID?

    public init() {}

    public var isRunning: Bool { owner != nil }

    /// The token of the new action. Nil while another one runs.
    public mutating func begin() -> UUID? {
        guard owner == nil else { return nil }
        owner = UUID()
        return owner
    }

    public mutating func end(_ token: UUID) {
        if owner == token { owner = nil }
    }
}
