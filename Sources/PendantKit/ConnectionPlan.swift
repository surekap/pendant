import Foundation

/// The decisions about the connection that depend on the system. It holds no Bluetooth objects, so it can be tested.
///
/// iOS suspends the app most of the time, and no timer runs then. Only a request that is open in the system brings the
/// app back when the Pendant returns. So on iOS a request is always made at once, and the system does the waiting.
struct ConnectionPlan: Sendable {
    enum System: Sendable { case mac, phone }

    let system: System
    /// The system did not accept a request with a delay. From then on every request is made without one.
    var systemDelayRefused = false

    init(system: System) { self.system = system }

    #if os(iOS)
    static let current = ConnectionPlan(system: .phone)
    #else
    static let current = ConnectionPlan(system: .mac)
    #endif

    /// On iOS the person adds the Pendant with the system's accessory picker.
    var mayScan: Bool { system == .mac }

    // MARK: The next step without a click

    enum Step: Equatable { case connect, scan, askToAdd, nothing }

    /// `known`: Bluetooth has an object for the remembered Pendant.
    func automaticStep(remembered: Bool, known: Bool, stopped: Bool) -> Step {
        if stopped { return .nothing }
        if remembered, known { return .connect }
        switch system {
        case .mac: return remembered ? .scan : .nothing
        case .phone: return .askToAdd
        }
    }

    // MARK: Waits

    enum Retry: Equatable {
        case timer(TimeInterval)
        /// Make the request now. The system starts it after `startDelay` seconds, also while the app is suspended.
        case request(startDelay: TimeInterval?)
    }

    func retry(after delay: TimeInterval) -> Retry {
        guard delay > 0 else { return .request(startDelay: nil) }
        switch system {
        case .mac: return .timer(delay)
        case .phone: return .request(startDelay: systemDelayRefused ? nil : delay)
        }
    }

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

    // MARK: After iOS started the app again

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
