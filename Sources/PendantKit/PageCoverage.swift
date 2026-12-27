import Foundation

/// Which pages of one read from the pendant the Mac holds, by index. A count cannot tell that page 6 was lost
/// when page 7 arrived; this can. The pendant frees every page up to an index, so a limit is only safe at the
/// end of an unbroken run of held pages that starts at the oldest page on the pendant.
struct PageCoverage {
    /// The pages the pendant held when the read began; nil while that is not known.
    private(set) var range: ClosedRange<Int>?
    private var rangeDecided = false
    /// Stored pages, and pages the pendant flagged as unreadable (it sent no data, so there is nothing to lose).
    /// Pages can arrive before the first status, so they are kept here and judged when the range is known.
    private var held = IndexSet()
    private(set) var highestArrived: Int?

    private static let validIndices = 0...Int(Int32.max)

    /// The first call decides for the whole read, also when its range is not valid: then no range is known.
    mutating func setRange(oldest: Int, newest: Int) {
        guard !rangeDecided else { return }
        rangeDecided = true
        guard oldest <= newest, Self.validIndices.contains(oldest), Self.validIndices.contains(newest) else { return }
        range = oldest...newest
    }

    /// Forgets which pages arrived, but not the range.
    mutating func startAgain() { (held, highestArrived) = (IndexSet(), nil) }

    /// The pendant freed its pages up to this one, so its oldest page is the next one. Nothing changes when `index` is not one
    /// of the known range, or is its end: pages are freed during a read only up to the page before the end.
    mutating func drop(through index: Int) {
        guard canDrop(through: index), let range else { return }
        self.range = (index + 1)...range.upperBound
        held.remove(integersIn: 0...index)
    }

    func canDrop(through index: Int) -> Bool { range.map { ($0.lowerBound..<$0.upperBound).contains(index) } ?? false }

    /// The page is one of the known range, or no range is known, and it is not held.
    func needs(_ index: Int) -> Bool {
        Self.validIndices.contains(index) && !held.contains(index) && range?.contains(index) ?? true
    }

    /// The page is in the vault. Encrypted pages count too; `StoredPageAckTracker` keeps those on the pendant.
    mutating func stored(_ index: Int) { hold(index) }

    /// The pendant said that it cannot read this page.
    mutating func flagged(_ index: Int) { hold(index) }

    /// The page arrived but is not held, because it could not be saved.
    mutating func arrived(_ index: Int) {
        guard Self.validIndices.contains(index) else { return }
        highestArrived = max(highestArrived ?? index, index)
    }

    private mutating func hold(_ index: Int) {
        guard Self.validIndices.contains(index) else { return }
        held.insert(index)
        arrived(index)
    }

    /// Every page of the known range is held.
    var isComplete: Bool {
        guard let range else { return false }
        return held.contains(integersIn: range)
    }

    /// Pages of the known range that are not held. Empty when no range is known.
    var missing: IndexSet {
        guard let range else { return IndexSet() }
        return IndexSet(integersIn: range).subtracting(held)
    }

    /// The oldest page of the known range, when it is not held.
    var missingOldestPage: Int? {
        guard let range, !held.contains(range.lowerBound) else { return nil }
        return range.lowerBound
    }

    /// A page at or after the end of the known range has arrived.
    var hasReachedEnd: Bool {
        guard let range, let highestArrived else { return false }
        return highestArrived >= range.upperBound
    }

    /// The lower of `proposed` and the end of the unbroken run of held pages that starts at the oldest page.
    /// Nil when nothing may be freed.
    func safeLimit(_ proposed: Int) -> Int? {
        guard let range, proposed >= range.lowerBound, held.contains(range.lowerBound),
              let run = held.rangeView.first(where: { $0.contains(range.lowerBound) }) else { return nil }
        return min(proposed, run.upperBound - 1)
    }
}
