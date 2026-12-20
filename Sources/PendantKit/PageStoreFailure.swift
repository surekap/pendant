import Foundation

/// A page that arrived and could not be stored: what it does to freeing, and what the person sees.
struct PageStoreFailure {
    static let collisionMessage = "Two different pages from the Pendant have the same number. Both are kept, and nothing is erased from the Pendant."
    private static let idProblem = "Nothing is copied from the Pendant, because its ID is not certain."

    let error: Error
    /// The pendant's page index. Nil when the message could not be read.
    let index: UInt64?

    init(_ error: Error, index: UInt64?) {
        self.error = error
        self.index = index
    }

    var isCollision: Bool {
        if case .payloadCollision = error as? PendantPageLedgerError { true } else { false }
    }

    static func idMessage(_ error: Error) -> String { "\(idProblem) \(String(describing: error))" }
    static func isIDMessage(_ message: String?) -> Bool { message?.hasPrefix(idProblem) ?? false }

    /// `count` is the number of failures on this connection, `current` the message shown now.
    func message(count: Int, current: String?) -> String {
        if error is PendantIDError { return Self.idMessage(error) }
        guard isCollision else {
            return "Could not store \(count) received pendant page(s). Last error: \(String(describing: error))"
        }
        // An ID problem stops everything and needs the person, so it stays in view.
        if let current, Self.isIDMessage(current) { return current }
        return Self.collisionMessage
    }

    /// A page was saved, so the vault works. That says nothing about a collision: only a good sync clears it.
    static func messageAfterSavedPage(_ current: String?) -> String? {
        current == collisionMessage ? current : nil
    }
}

extension StoredPageAckTracker {
    /// The pages before a failure may still be freed, but not after a collision: a number that was used twice makes
    /// the other numbers doubtful, and the delete command goes by number.
    mutating func recordFailure(_ failure: PageStoreFailure) {
        if failure.isCollision {
            recordFailure(index: nil, reason: "two different pages have the same number")
        } else {
            recordFailure(index: failure.index)
        }
    }
}
