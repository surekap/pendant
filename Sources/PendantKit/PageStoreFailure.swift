import Foundation

/// A page that arrived and could not be stored: what it does to freeing, and what the person sees.
struct PageStoreFailure {
    private static let clashProblem = "Two different pages from the Pendant have the same number."
    /// "More", because pages that were checked while they arrived can be freed earlier in the same sync.
    static let collisionMessage = "\(clashProblem) Both are kept, and nothing more is erased from the Pendant."
    static let clashUnknownMessage = "The folder RawPageVault/conflicting-pages could not be read, so nothing is erased from the Pendant."
    private static let idProblem = "Nothing is copied from the Pendant, because its ID is not certain."

    let error: Error
    /// The pendant's page index. Nil when the message could not be read.
    let index: UInt64?

    init(_ error: Error, index: UInt64?) {
        self.error = error
        self.index = index
    }

    /// Also when the second page could not be kept: the numbers are just as doubtful then.
    var isCollision: Bool {
        if case .payloadCollision = error as? PendantPageLedgerError { return true }
        return error is PendantConflictNotKept
    }

    static func idMessage(_ error: Error) -> String { "\(idProblem) \(String(describing: error))" }
    static func isIDMessage(_ message: String?) -> Bool { message?.hasPrefix(idProblem) ?? false }

    /// `count` is the number of failures on this connection.
    func message(count: Int) -> String {
        if error is PendantIDError { return Self.idMessage(error) }
        if let clash = error as? PendantConflictNotKept {
            return "\(Self.clashProblem) The second one could not be saved on this Mac, and nothing more is erased from the Pendant. "
                + "Last error: \(String(describing: clash.writeError))"
        }
        guard isCollision else {
            return "Could not store \(count) received pendant page(s). Last error: \(String(describing: error))"
        }
        return Self.collisionMessage
    }

    /// A good sync ends every problem but a clash whose pages still wait for a person (`pagesWait`), also from before a
    /// restart. A problem that is not over stays in front of it. `pagesWait` is nil when the folder could not be read.
    static func messageAfterSync(_ current: String?, succeeded: Bool, pagesWait: Bool?) -> String? {
        let problem = succeeded ? nil : current
        guard let pagesWait else {
            guard let problem else { return clashUnknownMessage }
            return problem.contains(clashUnknownMessage) ? problem : "\(problem) \(clashUnknownMessage)"
        }
        guard pagesWait else { return problem }
        guard let problem else { return collisionMessage }
        return problem.contains(clashProblem) ? problem : "\(problem) \(collisionMessage)"
    }

    /// A page was saved, so the vault works. That says nothing about a clash: only a good sync clears it.
    static func messageAfterSavedPage(_ current: String?) -> String? {
        guard let current, current.contains(clashProblem) else { return nil }
        return current.hasPrefix(clashProblem) ? current : collisionMessage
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
