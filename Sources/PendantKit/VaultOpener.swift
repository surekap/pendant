import Foundation

/// Opens the vault of raw pages away from the main thread: the list of pages can be long, and every raw file is
/// looked at once. Only one start runs at a time. A start that failed is tried again by the next `open`.
@MainActor
final class VaultOpener<Vault: Sendable> {
    private let make: @Sendable () throws -> Vault
    private var task: Task<Vault?, Never>?
    private(set) var vault: Vault?

    init(_ make: @escaping @Sendable () throws -> Vault) { self.make = make }

    /// The start that runs now, for a page that arrives meanwhile. It never begins one.
    func current() async -> Vault? {
        if let vault { return vault }
        return await task?.value
    }

    func open() async -> Vault? {
        if let vault { return vault }
        if let task { return await task.value }
        let make = make
        let started = Task.detached(priority: .userInitiated) { try? make() }
        task = started
        let opened = await started.value
        vault = opened
        task = nil
        return opened
    }
}
