import Foundation

/// Decides when the app should connect to the remembered pendant again.
/// It holds no timers and no Bluetooth objects, so it is easy to test.
public struct ReconnectPolicy: Sendable {
    public enum Event: Sendable {
        case linkLost, connectFailed, pairingFailed, ready, userStopped, userStarted
    }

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

    public init() {}

    /// True after the user stopped, or after a pairing failure. Only `userStarted` clears it.
    public var isStopped: Bool { stopped }

    public mutating func handle(_ event: Event) -> Action {
        switch event {
        case .userStarted:
            stopped = false
            failures = 0
            wasReady = false
            return .connect(after: 0)
        case .userStopped, .pairingFailed:
            stopped = true
            return .doNothing
        case .ready:
            failures = 0
            wasReady = true
            return .doNothing
        case .linkLost, .connectFailed:
            guard !stopped else { return .doNothing }
            if wasReady {
                // A link that worked is lost: try again at once, then back off.
                wasReady = false
                return .connect(after: 0)
            }
            let delay = Self.delays[min(failures, Self.delays.count - 1)]
            failures += 1
            return .connect(after: delay)
        }
    }

    /// `cancelPeripheralConnection` can deliver a late disconnect callback for an old attempt after a new
    /// attempt to the same peripheral has started. While the client waits for `didConnect`, such a callback
    /// is not a lost link.
    public static func classifyDisconnect(waitingForConnect: Bool, peripheralIsConnecting: Bool) -> DisconnectKind {
        guard waitingForConnect else { return .linkLost }
        return peripheralIsConnecting ? .ignore : .connectFailed
    }
}
