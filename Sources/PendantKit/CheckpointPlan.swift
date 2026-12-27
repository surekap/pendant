import Foundation

/// A checkpoint frees confirmed pages while the read goes on, so a lost connection costs only a short time.
/// This says when one is due, and how far it may go. `BeforeFreeing.decide` still judges every page.
struct CheckpointPlan {
    static let pause: TimeInterval = 15
    static let fewestPages = 20

    private var last: TimeInterval = 0

    /// `elapsed` is the time since the read began. The result is the last page of the unbroken run of held pages that
    /// `mayFree` allows, from the oldest page on. The end of the range always stays: a read must not lose its end.
    mutating func next(at elapsed: TimeInterval, coverage: PageCoverage, mayFree: (Int) -> Bool) -> Int? {
        guard elapsed - last >= Self.pause, let range = coverage.range, range.lowerBound < range.upperBound,
              let held = coverage.safeLimit(range.upperBound - 1) else { return nil }
        let end = (range.lowerBound...held).first { !mayFree($0) } ?? held + 1
        guard end - range.lowerBound >= Self.fewestPages else { return nil }
        last = elapsed
        return end - 1
    }
}
