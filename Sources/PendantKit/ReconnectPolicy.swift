import CoreBluetooth
import Foundation

/// Decides when the app should connect to the remembered pendant again.
/// It holds no timers and no Bluetooth objects, so it is easy to test.
public struct ReconnectPolicy: Sendable {
    public enum Event: Sendable {
        case linkLost, connectFailed, pairingFailed, ready, userStopped, userStarted
        /// An attempt ended with an error that may mean a broken pairing.
        case pairingSuspect
        /// An encryption error happened inside an attempt that is still going (a bootstrap retry).
        case encryptionErrorSeen
        /// The link has stayed ready for `stableReadyTime`. Only now are the retry delays forgotten.
        case readyStable
    }

    public enum PairingError: Equatable, Sendable {
        case broken, suspect, none
    }

    /// Suspect attempts in a row, without `ready`, that count as a broken pairing.
    public static let suspectLimit = 3
    /// The longest time from `didConnect` to `ready`. It is long enough to accept the pairing prompt.
    public static let readyTimeLimit: Duration = .seconds(120)
    /// How long a link must stay ready before a loss counts as a fresh one, with the retry delay back at the start.
    public static let stableReadyTime: Duration = .seconds(30)

    public enum Action: Equatable, Sendable {
        case connect(after: TimeInterval)
        case doNothing
    }

    /// What a `didDisconnectPeripheral` callback means.
    public enum DisconnectKind: Equatable, Sendable {
        case linkLost, connectFailed, ignore
    }

    /// Waits before the next try when the link never becomes ready. The last value repeats.
    public static let delays: [TimeInterval] = [5, 30, 120, 300]

    private var stopped = false
    private var failures = 0
    private var wasReady = false
    /// The one immediate retry after a link that was ready is used. It is given back by `readyStable`.
    private var immediateRetryUsed = false
    private var suspects = 0
    private var attemptHadEncryptionError = false
    private var pairingStop = false
    private(set) var tryingOnce = false

    public init() {}

    /// True after the user stopped, or after a pairing failure. A user action is required to clear it.
    public var isStopped: Bool { stopped }

    /// True when the policy stopped because of the pairing, so the screen can show the repair callout.
    public var stoppedBecauseOfPairing: Bool { stopped && pairingStop }

    /// A manual check after a pairing stop must never start another retry loop.
    mutating func tryOnce() -> Bool {
        guard stoppedBecauseOfPairing else { return false }
        tryingOnce = true
        stopped = false
        attemptHadEncryptionError = false
        return true
    }

    public mutating func handle(_ event: Event) -> Action {
        switch event {
        case .userStarted:
            tryingOnce = false
            stopped = false
            pairingStop = false
            failures = 0
            suspects = 0
            attemptHadEncryptionError = false
            wasReady = false
            immediateRetryUsed = false
            return .connect(after: 0)
        case .userStopped:
            tryingOnce = false
            stopped = true
            pairingStop = false
            return .doNothing
        case .pairingFailed:
            tryingOnce = false
            stopped = true
            pairingStop = true
            return .doNothing
        case .ready:
            tryingOnce = false
            // The delays are not reset here: a link that fails again just after `ready` must keep backing off.
            suspects = 0
            attemptHadEncryptionError = false
            wasReady = true
            return .doNothing
        case .readyStable:
            failures = 0
            immediateRetryUsed = false
            return .doNothing
        case .encryptionErrorSeen:
            attemptHadEncryptionError = true
            return .doNothing
        case .pairingSuspect:
            return failedAttempt(suspect: true)
        case .linkLost, .connectFailed:
            return failedAttempt(suspect: attemptHadEncryptionError)
        }
    }

    private mutating func failedAttempt(suspect: Bool) -> Action {
        attemptHadEncryptionError = false
        guard !stopped else { return .doNothing }
        if tryingOnce { return handle(.pairingFailed) }
        if suspect {
            suspects += 1
            if suspects >= Self.suspectLimit {
                stopped = true
                pairingStop = true
                return .doNothing
            }
        }
        if wasReady {
            wasReady = false
            // A link that worked is lost: try again at once, but only once until a link stays ready for a while.
            if !immediateRetryUsed {
                immediateRetryUsed = true
                return .connect(after: 0)
            }
        }
        let delay = Self.delays[min(failures, Self.delays.count - 1)]
        failures += 1
        return .connect(after: delay)
    }

    /// Sorts an error from a Bluetooth callback. `broken` needs the user to repair the pairing.
    /// `suspect` may be a pairing that is still being made, so it counts.
    public static func classifyPairingError(_ error: Error?) -> PairingError {
        if let code = (error as? CBError)?.code {
            switch code {
            case .peerRemovedPairingInformation, .tooManyLEPairedDevices: return .broken
            case .encryptionTimedOut: return .suspect
            default: break
            }
        }
        if let code = (error as? CBATTError)?.code,
           code == .insufficientEncryption || code == .insufficientAuthentication {
            return .suspect
        }
        return .none
    }

    /// `cancelPeripheralConnection` can deliver a late disconnect callback for an old attempt after a new
    /// attempt to the same peripheral has started. While the client waits for `didConnect`, such a callback
    /// is not a lost link.
    public static func classifyDisconnect(waitingForConnect: Bool, peripheralIsConnecting: Bool) -> DisconnectKind {
        guard waitingForConnect else { return .linkLost }
        return peripheralIsConnecting ? .ignore : .connectFailed
    }
}
