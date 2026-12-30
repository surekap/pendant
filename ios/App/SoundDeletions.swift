import Foundation

/// The recordings with own sound that the person deleted here, until the Mac confirmed that it deleted them too. An ID is
/// on the disk before its sound goes, so that parts which are still on their way cannot bring a recording back.
struct SoundDeletions {
    private let file: URL
    private(set) var ids: Set<UUID> = []

    /// A file that cannot be read is an error, never an empty list.
    init(file: URL) throws {
        self.file = file
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        ids = try JSONDecoder().decode(Set<UUID>.self, from: Data(contentsOf: file))
    }

    mutating func add(_ id: UUID) throws { try save(ids.union([id])) }
    mutating func confirmed(_ done: Set<UUID>) throws { try save(ids.subtracting(done)) }

    private mutating func save(_ new: Set<UUID>) throws {
        guard new != ids else { return }
        try JSONEncoder().encode(new).write(to: file, options: .atomic)
        // Through to the storage: it must also survive an empty battery.
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        try handle.synchronize()
        ids = new
    }
}
