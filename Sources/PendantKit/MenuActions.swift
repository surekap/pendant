import Foundation

/// What "Start at login" looks like and does. The app maps `SMAppService.Status` onto `LoginItemState`;
/// the decisions are here, so they can be tested.
public enum LoginItemState: Equatable, Sendable {
    /// Registered and allowed.
    case enabled
    /// Not registered.
    case disabled
    /// Registered, but the user must allow it under System Settings > General > Login Items.
    case requiresApproval

    public enum Action: Equatable, Sendable {
        case register, unregister, openSystemSettings, nothing
    }

    /// The text of the menu item and of the Settings row.
    public var title: String {
        self == .requiresApproval ? "Allow in System Settings" : "Start at login"
    }

    /// Whether the toggle shows as on. Only a login item that really runs counts.
    public var isOn: Bool { self == .enabled }

    /// What a click does. A login item that needs approval cannot be turned on by the app, so the click opens
    /// the Login Items page; turning it off is still possible.
    public func action(wantOn: Bool) -> Action {
        switch (self, wantOn) {
        case (.enabled, false): .unregister
        case (.enabled, true): .nothing
        case (.disabled, true): .register
        case (.disabled, false): .nothing
        case (.requiresApproval, true): .openSystemSettings
        case (.requiresApproval, false): .unregister
        }
    }

    /// The text for an error from `register()` or `unregister()`.
    public static func errorText(_ error: Error, registering: Bool) -> String {
        let verb = registering ? "turn on" : "turn off"
        return "Could not \(verb) Start at login: \(error.localizedDescription)"
    }
}

/// What a press of "Sync now" does to the one sync loop.
public enum SyncNowPolicy {
    public enum LoopPhase: Equatable, Sendable {
        /// Waiting out the delay to the next sync.
        case waiting
        /// Waiting for an older import to end before it syncs.
        case waitingForOldImport
        /// A sync is running.
        case syncing
    }

    public enum Action: Equatable, Sendable {
        /// End the wait now. The loop then syncs.
        case wakeNow
        /// Keep the request. The loop reads it when the old import ends, also when automatic sync is off.
        case remember
        case ignore
    }

    public static func action(isReady: Bool, phase: LoopPhase?) -> Action {
        guard isReady, let phase else { return .ignore }
        switch phase {
        case .waiting: return .wakeNow
        case .waitingForOldImport: return .remember
        case .syncing: return .ignore
        }
    }

    /// The "Sync now" item is enabled only when a Pendant is connected and no sync runs.
    public static func isEnabled(isReady: Bool, isSyncing: Bool) -> Bool { isReady && !isSyncing }
}
