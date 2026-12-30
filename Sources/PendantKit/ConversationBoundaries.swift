import Foundation

/// The user's cuts and joins of pendant audio, kept beside the library. The vault's pages never change, so
/// a cut is stored as the key of the page where a new conversation starts (`PendantPageIdentity.stableKey`)
/// and applied every time pages are assembled into encounters.
public struct ConversationBoundaries: Sendable, Equatable {
    private struct Stored: Codable {
        var version: Int? = nil
        var splitBefore: [String]
        var joinBefore: [String]
    }

    private var file: HistoryFile
    /// An unreadable history stays in place and blocks imports until restored.
    public var damagedFile: URL? { file.damagedFile }
    public var historyProblem: HistoryProblem? { file.problem }
    public func validateHistory() throws { try file.validate() }
    /// Pages where a new conversation always starts.
    public private(set) var splitBefore: Set<String>
    /// Pages where the silence-gap rule must not start a new conversation.
    public private(set) var joinBefore: Set<String>

    public init(fileURL: URL) {
        var stored: Stored?
        file = HistoryFile(fileURL) { data in
            let value = try JSONDecoder().decode(Stored.self, from: data)
            guard value.version == nil || value.version == 1 else { throw HistoryProblem.unsupportedVersion }
            stored = value
        }
        splitBefore = Set(stored?.splitBefore ?? [])
        joinBefore = Set(stored?.joinBefore ?? [])
    }

    /// Start a new conversation at these pages.
    public mutating func split(at keys: [String]) throws {
        var split = splitBefore, join = joinBefore
        split.formUnion(keys)
        join.subtract(keys)
        try save(split: split, join: join)
    }

    /// Make these pages continue the conversation before them: undoes a cut of ours, or else overrides the silence gap.
    public mutating func join(at keys: [String]) throws {
        let result = Self.joined(splitBefore, joinBefore, keys)
        try save(split: result.split, join: result.join)
    }

    /// Back to how it was, after a cut that made no recordings.
    public mutating func restore(_ earlier: ConversationBoundaries) throws {
        try save(split: earlier.splitBefore, join: earlier.joinBefore)
    }

    private static func joined(_ split: Set<String>, _ join: Set<String>, _ keys: [String]) -> (split: Set<String>, join: Set<String>) {
        var split = split, join = join
        for key in keys {
            if split.remove(key) == nil { join.insert(key) }
        }
        return (split, join)
    }

    private mutating func save(split: Set<String>, join: Set<String>) throws {
        guard split != splitBefore || join != joinBefore else { return }
        let data = try JSONEncoder().encode(Stored(splitBefore: split.sorted(), joinBefore: join.sorted()))
        try file.write(data)
        splitBefore = split
        joinBefore = join
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.splitBefore == rhs.splitBefore && lhs.joinBefore == rhs.joinBefore }

    /// An assembler for how things would be after `join(at: keys)`, to look before committing to it.
    public func assembler(encounterGapMilliseconds: UInt64, afterJoining keys: [String]) -> PendantSessionAssembler {
        let result = Self.joined(splitBefore, joinBefore, keys)
        return PendantSessionAssembler(
            encounterGapMilliseconds: encounterGapMilliseconds,
            forcedSplitKeys: result.split,
            suppressedSplitKeys: result.join
        )
    }

    /// An assembler for how things would be after `split(at: keys)`.
    func assembler(encounterGapMilliseconds: UInt64, afterSplitting keys: [String]) -> PendantSessionAssembler {
        PendantSessionAssembler(
            encounterGapMilliseconds: encounterGapMilliseconds,
            forcedSplitKeys: splitBefore.union(keys),
            suppressedSplitKeys: joinBefore.subtracting(keys)
        )
    }

    /// An assembler that applies these cuts and joins.
    public func assembler(encounterGapMilliseconds: UInt64) -> PendantSessionAssembler {
        PendantSessionAssembler(
            encounterGapMilliseconds: encounterGapMilliseconds,
            forcedSplitKeys: splitBefore,
            suppressedSplitKeys: joinBefore
        )
    }
}
