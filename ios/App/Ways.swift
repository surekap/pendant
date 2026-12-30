import Foundation
import PendantKit

/// The way to the Mac for an iPhone with a link code: Tailscale, and iCloud while Tailscale does not answer. Only one way
/// sends at a time. It confirms nothing: on both ways, only the hash in the answer of the Mac does.
struct Ways: Codable, Equatable {
    enum Step: Equatable { case nothing, openICloud, closeICloud, useICloud, useCode }

    static let silence: TimeInterval = 900
    /// How often Tailscale is asked in the background. On the screen, `MacAskPlan.pause` counts.
    static let backgroundPause: TimeInterval = 900

    /// The name of the Mac in the iCloud link, as it said over Tailscale. Nil: it does not use iCloud.
    private(set) var mac: String?
    /// The first question over Tailscale that got no answer. Nil after each answer.
    private(set) var silentSince: Date?
    /// The last one. Both count, because the app sleeps between them: one old error is no long silence.
    private(set) var silentUntil: Date?
    /// The Mac refused the key. Then iCloud may not bring this iPhone back.
    private(set) var isRefused = false
    /// iCloud is the way now.
    private(set) var isHelping = false

    /// A good answer over Tailscale.
    mutating func answered(mac: String?) { self = Ways(mac: mac) }
    /// Any other answer over Tailscale: the Mac is there.
    mutating func isThere() { (silentSince, silentUntil) = (nil, nil) }
    mutating func wasSilent(at now: Date) {
        if silentSince.map({ $0 > now }) ?? true { silentSince = now } // also after a change of the clock
        silentUntil = now
    }
    mutating func refused() { (isRefused, isHelping, silentSince, silentUntil) = (true, false, nil, nil) }
    mutating func changed(toICloud: Bool) { isHelping = toICloud }

    /// `isAllowed`: this build has iCloud, and the person did not turn the help off. `status`: nil while iCloud is closed.
    func step(isAllowed: Bool, status: CloudStatus?) -> Step {
        if isHelping {
            guard isAllowed, mac != nil, let status else { return .useCode }
            return status == .starting || status.canSend ? .nothing : .useCode
        }
        guard isAllowed, mac != nil, !isRefused, let silentSince, let silentUntil, silentUntil.timeIntervalSince(silentSince) >= Self.silence else { return status == nil ? .nothing : .closeICloud }
        return switch status {
        case nil: .openICloud
        case .ready, .waitsForAnswer, .macIsSilent: .useICloud // iCloud was reached just now, and it has the same Mac
        default: .nothing
        }
    }

    /// The Mac says its name only while its iCloud link is open, so it is asked again when all is well.
    func mustAskForTheName(last: Date?, at now: Date) -> Bool { last.map { abs(now.timeIntervalSince($0)) >= (mac == nil ? 3_600 : 21_600) } ?? false }

    /// While iCloud helps: ask Tailscale again.
    static func mustAskAgain(onScreen: Bool, last: Date?, at now: Date) -> Bool {
        last.map { abs(now.timeIntervalSince($0)) >= (onScreen ? MacAskPlan.pause : backgroundPause) } ?? true
    }

    private static let key = "Phone.ways", offKey = "Phone.iCloudMayNotHelp"
    static func load(_ settings: UserDefaults = .standard) -> Ways { settings.data(forKey: key).flatMap { try? JSONDecoder().decode(Ways.self, from: $0) } ?? Ways() }
    func save(_ settings: UserDefaults = .standard) { settings.set(try? JSONEncoder().encode(self), forKey: Self.key) }
    static var mayHelp: Bool {
        get { !UserDefaults.standard.bool(forKey: offKey) }
        set { UserDefaults.standard.set(!newValue, forKey: offKey) }
    }
}
