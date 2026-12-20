import Domain
import Foundation
import PendantKit
import UIKit

/// The folders of the app: not in the iCloud backup, and readable after the first unlock.
enum Storage {
    /// Pages and the Pendant ID. `PendantClient` uses this folder.
    static let library = AppIdentity.libraryRoot()
    static let vault = library.appendingPathComponent("RawPageVault", isDirectory: true)
    /// The log, the confirmed pages and the mark of the first unlock.
    static let notes = library.deletingLastPathComponent().appendingPathComponent("PhoneTest", isDirectory: true)
    static let unlockMark = notes.appendingPathComponent("unlocked")
    static let confirmedPages = notes.appendingPathComponent("confirmed-pages")

    /// New files take the protection of their folder.
    static func prepare() throws {
        for folder in [library, notes] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: folder.path)
            var values = URLResourceValues(), url = folder
            values.isExcludedFromBackup = true
            try url.setResourceValues(values)
        }
    }
}

/// Asks iOS for more time while something must be finished in the background.
@MainActor
final class ExtraTime {
    private var id = UIBackgroundTaskIdentifier.invalid

    init(_ name: String, expired: @escaping @MainActor () -> Void = {}) {
        id = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            MainActor.assumeIsolated {
                expired()
                self?.end()
            }
        }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}

/// Battery, power and space, for the log.
@MainActor
enum DeviceFacts {
    static func line() -> String {
        let device = UIDevice.current
        device.isBatteryMonitoringEnabled = true
        let charging = switch device.batteryState {
        case .charging: "charging"
        case .full: "full"
        case .unplugged: "unplugged"
        default: "unknown"
        }
        let level = device.batteryLevel < 0 ? "unknown" : "\(Int((device.batteryLevel * 100).rounded()))%"
        let refresh = switch UIApplication.shared.backgroundRefreshStatus {
        case .available: "on"
        case .denied: "off"
        case .restricted: "restricted"
        default: "unknown"
        }
        let free = FreeDisk.bytes(at: Storage.library).map { "\($0 / 1_000_000)MB" } ?? "unknown"
        return "iphone battery=\(level) power=\(charging) low-power-mode=\(ProcessInfo.processInfo.isLowPowerModeEnabled ? "on" : "off") background-refresh=\(refresh) free=\(free)"
    }
}
