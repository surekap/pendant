import Foundation
import PendantKit

/// The two switches. Both are off until the person turns them on.
struct FreeingSettings: Equatable {
    private static let mainKey = "Phone.freeing", tripKey = "Phone.freeingWithoutMac"

    /// Frees what the Mac has confirmed.
    var isOn = false { didSet { if !isOn { alsoWithoutMac = false } } }
    /// The rule for a long trip. It means nothing while `isOn` is false.
    var alsoWithoutMac = false { didSet { if alsoWithoutMac, !isOn { alsoWithoutMac = false } } }

    init() {}
    init(_ defaults: UserDefaults) {
        isOn = defaults.bool(forKey: Self.mainKey)
        alsoWithoutMac = isOn && defaults.bool(forKey: Self.tripKey)
    }

    func save(_ defaults: UserDefaults) {
        defaults.set(isOn, forKey: Self.mainKey)
        defaults.set(alsoWithoutMac, forKey: Self.tripKey)
    }
}

/// Decides for each page if the Pendant may remove it. `PendantClient` asks this only after it has read the page again
/// from the disk of the iPhone and compared its hash, with everything written through to the storage (F_FULLFSYNC).
struct FreeingGate {
    static let silence: TimeInterval = 24 * 3_600
    static let audio: TimeInterval = 6 * 3_600
    /// Measured on the real Pendant: 39 pages hold one minute.
    static let secondsOfAPage = 60.0 / 39

    var settings = FreeingSettings()
    /// The last good answer of the Mac.
    var lastAnswer: Date?
    /// The audio on the Pendant.
    var usedPages: Int?

    static func audio(inPages pages: Int) -> TimeInterval { Double(pages) * secondsOfAPage }

    /// The Mac was not there for a day, and the Pendant gets full. An unknown time or an unknown number is a no.
    func isLongTrip(at now: Date) -> Bool {
        guard settings.isOn, settings.alsoWithoutMac, let lastAnswer, let usedPages else { return false }
        return now.timeIntervalSince(lastAnswer) >= Self.silence && Self.audio(inPages: usedPages) > Self.audio
    }

    /// `stored` is the hash of the page on the disk of the iPhone, `confirmed` the one that the Mac gave. Nil: there is none.
    func mayFree(stored: String, confirmed: String?, at now: Date) -> Bool {
        guard settings.isOn else { return false }
        return confirmed == stored || isLongTrip(at: now)
    }
}

/// One test, asked for with `--free-test <pages>` or with the button. It survives a new start of the app, but not for long:
/// nobody expects it the next day.
struct FreeingTestRequest: Codable, Equatable {
    static let lasts: TimeInterval = 6 * 3_600
    var pages: Int
    var asked: Date

    func isOver(at now: Date) -> Bool { !(0..<Self.lasts).contains(now.timeIntervalSince(asked)) }
}

/// When the test may run, and which pages it takes. It is stricter than the freeing itself.
enum FreeingTestPlan {
    static let allowed = 1...50, usual = 5

    enum Decision: Equatable {
        case wait(String)
        /// Free exactly the pages from the oldest one up to this one.
        case free(through: Int)
    }

    /// `used` pages are on the Pendant, from `oldest` on. `newestRead` was the newest one when the last complete read began.
    /// What the Pendant recorded after that does not need to be on the Mac.
    static func decide(count: Int, oldest: Int, used: Int, newestRead: Int, isConfirmed: (Int) -> Bool) -> Decision {
        guard allowed.contains(count), oldest >= 0, used > 0 else { return .wait("the number of pages is not possible") }
        let last = oldest + count - 1, newest = oldest + used - 1
        guard last < min(newest, newestRead) else { return .wait("the Pendant holds too few pages") }
        if let first = (oldest...min(newest, newestRead)).first(where: { !isConfirmed($0) }) { return .wait("the Mac has not confirmed page \(first) and maybe others") }
        return .free(through: last)
    }
}
