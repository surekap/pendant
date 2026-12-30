import Foundation

/// Where a person is in the welcome tour. Every step can be skipped, and a skipped step is remembered as "later".
public struct TourProgress: Equatable, Sendable {
    public let ids: [String]
    public private(set) var index = 0
    public private(set) var later: [String] = []
    public private(set) var isFinished: Bool

    /// `startAt`: the step to open at, for a picture or a test. An unknown step opens the first one.
    public init(ids: [String], startAt: String? = nil) {
        self.ids = ids
        isFinished = ids.isEmpty
        index = startAt.flatMap { ids.firstIndex(of: $0) } ?? 0
    }

    public var current: String? { isFinished ? nil : ids[index] }
    public var isFirst: Bool { index == 0 }
    public var isLast: Bool { index == ids.count - 1 }

    /// The step is done, or it only informs: go on.
    public mutating func next() { move(skips: false) }

    /// "Skip for now": go on, and keep the step for later.
    public mutating func skip() { move(skips: true) }

    public mutating func back() {
        guard !isFinished, index > 0 else { return }
        index -= 1
        later.removeAll { $0 == ids[index] }
    }

    private mutating func move(skips: Bool) {
        guard let current else { return }
        if skips, !later.contains(current) { later.append(current) }
        if isLast { isFinished = true } else { index += 1 }
    }
}

/// What the tour keeps between starts of the app.
public enum TourStore {
    /// True while the tour is open. A menu command or a button sets it to open the tour again.
    public static let openKey = "Look.tour.open"
    static let seenKey = "Look.tour.seen"

    /// Should a question of the system wait? Yes while the tour is open, and before the app decided at its first start
    /// if the tour opens: a question on top of the tour hides it. Ask again when the tour closes.
    public static func holdsQuestions(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: openKey) || !defaults.bool(forKey: seenKey)
    }

    /// Call at the first screen of the app. It opens the tour one time, for a person who has no data yet.
    /// A person who updates an app that has data is not stopped by a tour: they can open it themselves.
    public static func openAtFirstStart(hasData: Bool, defaults: UserDefaults = .standard) {
        guard !defaults.bool(forKey: seenKey) else { return }
        defaults.set(true, forKey: seenKey)
        if !hasData { defaults.set(true, forKey: openKey) }
    }
}
