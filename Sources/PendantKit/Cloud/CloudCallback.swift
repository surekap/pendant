import Foundation

/// The border between Apple's sync engine and the app. Only `CloudKitLink` uses it.
///
/// `CKSyncEngine` ends the app when a call into it comes from its own callback, because it would wait for itself. It knows
/// this from task-local values, and a plain `Task` inherits them, also when it runs much later. So the app never gets these
/// values, and no call into the engine has them.
enum CloudCallback {
    private final class Turn: @unchecked Sendable {
        private let lock = NSLock()
        private var over = false
        var isOver: Bool { lock.withLock { over } }
        func end() { lock.withLock { over = true } }
    }

    @TaskLocal private static var turn: Turn?

    /// Gives an event to the app, and waits until the app has used it.
    static func tell<Answer: Sendable>(_ work: @escaping @Sendable () async -> Answer) async -> Answer {
        let turn = Turn()
        defer { turn.end() }
        return await Task.detached { await $turn.withValue(turn) { await work() } }.value
    }

    /// A call into the engine. While the handler that it comes from still runs, it only starts: the engine can be waiting
    /// for that handler.
    static func enter(_ work: @escaping @Sendable () async -> Void) async {
        let task = Task.detached(operation: work)
        if turn?.isOver ?? true { await task.value }
    }
}
