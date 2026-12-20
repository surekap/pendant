import CoreBluetooth
import Foundation

/// The decisions about the connection that depend on the system. It holds no Bluetooth objects, so it can be tested.
///
/// iOS suspends the app most of the time, and no timer runs then. Only a request that is open in the system brings the
/// app back when the Pendant returns. So on iOS a request is made at once, and the system does the waiting. Only when the
/// system refuses to wait, the app pauses for a moment itself, and asks the system to keep it running meanwhile.
struct ConnectionPlan: Sendable {
    enum System: Sendable { case mac, phone }

    let system: System
    /// Requests with a delay end before the delay has passed. Until a link becomes ready, the app then pauses itself.
    private var systemDelayRefused = false
    private var earlyDisconnects = 0
    /// Long enough to end a loop of requests that fail at once, short enough for the time the app may run.
    static let shortestPause: TimeInterval = 5

    init(system: System) { self.system = system }

    #if os(iOS)
    static let current = ConnectionPlan(system: .phone)
    #else
    static let current = ConnectionPlan(system: .mac)
    #endif

    /// On iOS the person adds the Pendant with the system's accessory picker.
    var mayScan: Bool { system == .mac }

    // MARK: The next step without a click

    enum Step: Equatable {
        case connect, scan, nothing
        /// `again`: a Pendant is remembered, but the system does not know it.
        case askToAdd(again: Bool)
    }

    /// `known`: Bluetooth has an object for the remembered Pendant.
    func automaticStep(remembered: Bool, known: Bool, stopped: Bool) -> Step {
        if stopped { return .nothing }
        if remembered, known { return .connect }
        switch system {
        case .mac: return remembered ? .scan : .nothing
        case .phone: return .askToAdd(again: remembered)
        }
    }

    // MARK: Waits

    enum Retry: Equatable {
        case timer(TimeInterval)
        /// Make the request now. The system starts it after `startDelay` seconds, also while the app is suspended.
        case request(startDelay: TimeInterval?)
        /// Wait in the app, which must be kept running until the request is made.
        case pause(TimeInterval)
    }

    func retry(after delay: TimeInterval) -> Retry {
        guard delay > 0 else { return .request(startDelay: nil) }
        switch system {
        case .mac: return .timer(delay)
        case .phone: return systemDelayRefused ? .pause(Self.shortestPause) : .request(startDelay: delay)
        }
    }

    enum RequestEnd {
        /// The error does not matter for the decision: iOS may give any code here, or none.
        case failed(Error?)
        case disconnected
    }

    /// A request ended without a link. `delay` is its start delay, and `time` is how long it was open, by a clock that
    /// also runs while the app is suspended. The system cannot have tried before the delay had passed, so an earlier end
    /// is a refusal. One early disconnect may be the late callback of the link before, so only the second one counts.
    mutating func requestEnded(_ end: RequestEnd, delay: TimeInterval?, after time: Duration) {
        guard system == .phone, let delay, time < .seconds(delay) else { return }
        switch end {
        case .failed:
            systemDelayRefused = true
        case .disconnected:
            earlyDisconnects += 1
            if earlyDisconnects > 1 { systemDelayRefused = true }
        }
    }

    mutating func linkOpened() { earlyDisconnects = 0 }

    mutating func becameReady() { systemDelayRefused = false }

    /// `ReconnectPolicy.readyTimeLimit` in steps. On iOS one long sleep would be over when the app runs again after it was
    /// suspended, and would end a link that is fine. A short step that ends late counts as one step only.
    var readyLimit: (steps: Int, each: Duration) {
        switch system {
        case .mac: (1, ReconnectPolicy.readyTimeLimit)
        case .phone: (24, ReconnectPolicy.readyTimeLimit / 24)
        }
    }

    /// Asked when a link is lost. On iOS the timer for `readyStable` may not have run, so the clock decides.
    func wasStable(readyFor time: Duration?) -> Bool {
        guard system == .phone, let time else { return false }
        return time >= ReconnectPolicy.stableReadyTime
    }

    /// A link that is open for this long and not ready is started again by `reconnectIfNeeded`. `readyLimit` counts only
    /// the time in which the app runs, which can take hours on iOS.
    func isStalled(openFor time: Duration?) -> Bool {
        guard system == .phone, let time else { return false }
        return time >= ReconnectPolicy.readyTimeLimit
    }

    /// Asked by `reconnectIfNeeded` while the client waits for the Pendant. When iOS wakes the app for a new link, this can
    /// be asked before `didConnect` was handled: to cancel would drop the link. A request that waits out a delay is not kept.
    func keepsRequest(link: Link, delayed: Bool) -> Bool {
        guard system == .phone else { return false }
        switch link {
        case .connected: return true
        case .connecting: return !delayed
        case .disconnected: return false
        }
    }

    // MARK: After iOS started the app again

    /// `unknown` says nothing yet. Every other state than on means that the restored links and requests are gone.
    static func keepsRestored(in state: CBManagerState) -> Bool { state == .unknown }

    enum Link: Equatable { case connected, connecting, disconnected }
    enum Restored: Equatable { case findServices, request, letGo }

    /// What to do with a peripheral that iOS gives back. A request that is open is made again: for the same peripheral
    /// that gives no second connection. `remembered` is nil when nothing must connect.
    static func restored(id: UUID, link: Link, remembered: UUID?) -> Restored {
        guard id == remembered else { return .letGo }
        return link == .connected ? .findServices : .request
    }

    // MARK: A Pendant from the accessory picker

    enum Adoption: Equatable { case startBluetooth, waitForBluetooth, keepLink, connect(droppingOldLink: Bool) }

    /// `linkedTo` is the peripheral of the current link or request. `delayed`: that request waits out a start delay.
    static func adopt(_ id: UUID, linkedTo: UUID?, delayed: Bool = false, enabled: Bool, poweredOn: Bool) -> Adoption {
        guard enabled else { return .startBluetooth }
        guard poweredOn else { return .waitForBluetooth }
        if linkedTo == id, !delayed { return .keepLink }
        return .connect(droppingOldLink: linkedTo != nil)
    }
}
