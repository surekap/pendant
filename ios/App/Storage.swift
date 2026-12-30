import Domain
import Foundation
import Network
import PendantKit
import UIKit

/// The folders of the app: not in the iCloud backup, and readable after the first unlock.
enum Storage {
    /// Pages and the Pendant ID. `PendantClient` uses this folder.
    static let library = AppIdentity.libraryRoot()
    static let vault = library.appendingPathComponent("RawPageVault", isDirectory: true)
    /// The log, the confirmed pages, the saved library of the Mac, and the changes for it. The test app had another folder,
    /// so its list of confirmed pages is never read: its receiver was not the Pendant app.
    static let notes = library.deletingLastPathComponent().appendingPathComponent("PendantPhone", isDirectory: true)
    static let unlockMark = notes.appendingPathComponent("unlocked")
    static let confirmedPages = notes.appendingPathComponent("confirmed-pages")
    /// Calls to the Mac that are on their way through iCloud.
    static let cloud = notes.appendingPathComponent("cloud", isDirectory: true)
    static let bundles = notes.appendingPathComponent("bundles", isDirectory: true)
    /// Sound from the Mac, and sound made from own pages. Both are copies and can be made again.
    static let audio = notes.appendingPathComponent("audio", isDirectory: true)
    static let ownAudio = FileManager.default.temporaryDirectory.appendingPathComponent("own-audio", isDirectory: true)

    /// Sound files from other apps, until the Mac has them.
    static let imports = notes.appendingPathComponent("imports", isDirectory: true)

    /// Draft texts, and the sound for the speech engine while one is made.
    static let quickTexts = notes.appendingPathComponent("quick-texts", isDirectory: true)
    static let quickSound = FileManager.default.temporaryDirectory.appendingPathComponent("quick-sound", isDirectory: true)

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

/// Asks iOS for more time while something must be finished in the background. iOS ends an app that does not end its task,
/// so this object keeps itself until `end()`, also when nobody else holds it any more.
@MainActor
final class ExtraTime {
    /// What iOS does. The tests give their own.
    struct System {
        var begin: @MainActor (String, @escaping @MainActor @Sendable () -> Void) -> UIBackgroundTaskIdentifier
        var end: @MainActor (UIBackgroundTaskIdentifier) -> Void
        @MainActor static let iOS = System(begin: { UIApplication.shared.beginBackgroundTask(withName: $0, expirationHandler: $1) },
                                           end: { UIApplication.shared.endBackgroundTask($0) })
    }

    private var id = UIBackgroundTaskIdentifier.invalid
    private let system: System

    init(_ name: String, system: System = .iOS, expired: @escaping @MainActor () -> Void = {}) {
        self.system = system
        id = system.begin(name) {
            expired()
            self.end()
        }
    }

    func end() {
        guard id != .invalid else { return }
        system.end(id)
        id = .invalid
    }
}

/// The network of the iPhone, and each change of it.
@MainActor
final class NetworkWatch {
    private(set) var facts: NetworkFacts?
    private let monitor = NWPathMonitor()

    func start(changed: @escaping @MainActor (NetworkFacts) -> Void) {
        monitor.pathUpdateHandler = { [weak self] path in
            let facts = NetworkFacts(isConnected: path.status == .satisfied, usesWiFi: path.usesInterfaceType(.wifi),
                                     usesMobile: path.usesInterfaceType(.cellular), isExpensive: path.isExpensive, isConstrained: path.isConstrained)
            MainActor.assumeIsolated {
                guard let self, facts != self.facts else { return }
                self.facts = facts
                changed(facts)
            }
        }
        monitor.start(queue: .main)
    }
}

/// Battery, power and space, for the log.
@MainActor
enum DeviceFacts {
    /// The time asleep counts too.
    static var secondsSincePhoneStarted: Int { Int(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1_000_000_000) }

    /// From the moment when iOS made the process, so also the time before the first line of this app.
    static var millisecondsSinceAppStarted: Int {
        var info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.stride, name = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&name, 4, &info, &size, nil, 0) == 0 else { return -1 }
        let start = info.kp_proc.p_starttime
        return Int((Date.now.timeIntervalSince1970 - Double(start.tv_sec) - Double(start.tv_usec) / 1_000_000) * 1_000)
    }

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
