import Domain
import Foundation

/// Configured transfer routes are independent of the providers that process a recording.
public struct PhoneRoutes: Equatable, Sendable {
    public var tailscale: Bool
    public var iCloud: Bool

    public init(tailscale: Bool, iCloud: Bool) { (self.tailscale, self.iCloud) = (tailscale, iCloud) }

    public var label: String {
        switch (tailscale, iCloud) {
        case (true, true): "Tailscale and iCloud"
        case (true, false): "Tailscale"
        case (false, true): "iCloud"
        case (false, false): "Off"
        }
    }

    public func removingCode(stopBoth: Bool) -> Self { Self(tailscale: false, iCloud: iCloud && !stopBoth) }
}

/// Who reads the recordings from the Pendant. In the settings of the app, so that it can be set before the first start:
/// `defaults write capital.sureka.pendant Pendant.collector iPhone` (or `mac`), and
/// `defaults write capital.sureka.pendant Pendant.phoneLinkPort -int 8765`.
public enum PendantCollector: String, CaseIterable, Sendable {
    case mac, iPhone

    public static let defaultsKey = "Pendant.collector"
    public static let portKey = "Pendant.phoneLinkPort"

    /// Any spelling of "iphone" counts, so that a small mistake does not make the Mac connect to the Pendant.
    public static func load(from defaults: UserDefaults) -> PendantCollector {
        defaults.string(forKey: defaultsKey)?.lowercased() == "iphone" ? .iPhone : .mac
    }
    public func save(to defaults: UserDefaults) { defaults.set(rawValue, forKey: Self.defaultsKey) }

    public static func port(from defaults: UserDefaults) -> Int {
        let port = defaults.integer(forKey: portKey)
        return (1...65_535).contains(port) ? port : PhoneLink.defaultPort
    }
}

/// The key of the linked iPhone: `phone-link.key` in the library folder, 64 small hexadecimal digits, with or without a new
/// line after them, and only for this user (mode 0600). No file: no iPhone is linked, and the Mac listens to nothing.
public struct PhoneLinkKeyFile: Sendable {
    public enum Problem: Error { case damaged }
    public static let fileName = "phone-link.key"

    private let folder: URL
    private var file: URL { folder.appendingPathComponent(Self.fileName) }

    public init(libraryFolder: URL) { folder = libraryFolder }

    /// Throws for a file that cannot be used. It is never replaced by itself.
    public func load() throws -> String? {
        let data: Data
        do { data = try Data(contentsOf: file) } catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
        let key = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard PhoneLinkCode.isKey(key) else { throw Problem.damaged }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        return key
    }

    /// Takes the place of an older key. The file never has other permissions, also not for a moment.
    public func save(_ key: String) throws {
        try SecretFile.write(Data((key + "\n").utf8), to: file)
    }

    public func remove() throws {
        do { try FileManager.default.removeItem(at: file) } catch let error as CocoaError where error.code == .fileNoSuchFile {}
    }
}

/// A file that only the owner's account can read.
enum SecretFile {
    static func write(_ data: Data, to file: URL) throws {
        let folder = file.deletingLastPathComponent(), new = folder.appendingPathComponent(".\(file.lastPathComponent)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        guard FileManager.default.createFile(atPath: new.path, contents: data, attributes: [.posixPermissions: 0o600]) else { throw CocoaError(.fileWriteUnknown) }
        do {
            try DiskFlush.disk.writeOut(new)
            guard rename(new.path, file.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            try DiskFlush.disk.writeOut(folder)
        } catch {
            try? FileManager.default.removeItem(at: new)
            throw error
        }
    }
}

/// Runs one piece of work at a time, in the order of the calls.
public actor OneAtATime {
    private var isBusy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    public init() {}

    public func run<T: Sendable>(_ work: @Sendable () async throws -> T) async rethrows -> T {
        if isBusy { await withCheckedContinuation { waiting.append($0) } } else { isBusy = true }
        defer { if waiting.isEmpty { isBusy = false } else { waiting.removeFirst().resume() } }
        return try await work()
    }
}

/// Work that many events ask for, such as the import after new pages. It waits until no event came for `settle` seconds, but
/// not longer than `interval`, so that many uploads in a row give one import. It starts at most one time in each interval,
/// and always one more time after the last event. Work that returns false runs again after `retry`.
@MainActor
public final class SpacedWork {
    private let settle: TimeInterval, interval: TimeInterval, retry: TimeInterval
    private let now: @MainActor () -> ContinuousClock.Instant
    private let sleep: @MainActor (TimeInterval) async -> Void
    private let work: @MainActor () async -> Bool
    private var requests = 0
    private var isRunning = false

    /// `now` and `sleep` are for the tests, which move the time by hand.
    public init(settle: TimeInterval, interval: TimeInterval, retry: TimeInterval, now: @escaping @MainActor () -> ContinuousClock.Instant = { .now },
                sleep: @escaping @MainActor (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) }, work: @escaping @MainActor () async -> Bool) {
        self.settle = settle
        self.interval = interval
        self.retry = retry
        self.now = now
        self.sleep = sleep
        self.work = work
    }

    public func request() {
        requests += 1
        guard !isRunning else { return }
        isRunning = true
        Task {
            while requests > 0 {
                let end = now() + .seconds(interval)
                var seen = 0
                while seen != requests, now() < end {
                    seen = requests
                    await sleep(settle)
                }
                requests = 0
                let worked = await work()
                if !worked { requests += 1 }
                // Also without a new request, so that the next one keeps its distance.
                await sleep(worked ? interval : retry)
            }
            isRunning = false
        }
    }
}
