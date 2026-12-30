import AppKit
import CloudKit
import Combine
import Domain
import Foundation
import PendantKit

/// The iCloud link on the Mac: the switch, and the clock for `CloudMacDesk`, which has the rules and the tests.
/// It uses the handlers of the server for Tailscale.
@MainActor
final class CloudLinkController: ObservableObject {
    static let key = "Pendant.cloudLink"
    private static let libraryEvery: TimeInterval = 300

    @Published private(set) var isOn: Bool
    @Published private(set) var status = CloudStatus.starting
    @Published private(set) var lastCall: Date?

    private let library: LibraryController
    private let defaults: UserDefaults
    private var handlers: PhoneLinkHandlers?
    private var knows: @Sendable (String) async -> Bool = { _ in false }
    private var log: @Sendable (String) -> Void = { _ in }
    private var desk: CloudMacDesk?
    private var link: CloudKitLink?
    /// One start or stop at a time: two engines for one database break each other.
    private var turning: Task<Void, Never>?
    private var lastLook: Date?
    private var clocks: [Task<Void, Never>] = []
    private var subscriptions: Set<AnyCancellable> = []
    private let activity = BackgroundActivityHold(
        begin: { ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Waiting for the iPhone through iCloud") },
        end: { ProcessInfo.processInfo.endActivity($0) })

    /// A library for tests or screenshots must never take the link by itself.
    private static let isUsualLibrary = ProcessInfo.processInfo.environment["LESSLIMITLESS_LIBRARY"]?.isEmpty ?? true

    init(library: LibraryController, defaults: UserDefaults) {
        (self.library, self.defaults) = (library, defaults)
        // On by itself. Only the switch turns it off, and that stays.
        isOn = CloudRights.ofThisApp != nil && Self.isUsualLibrary && defaults.object(forKey: Self.key) as? Bool ?? true
    }

    /// False in a build without the rights: then nothing about iCloud is shown.
    var isAvailable: Bool { CloudRights.ofThisApp != nil }

    /// What the person must do. Nil when nothing is wrong.
    var problem: String? { isOn && status.isProblem ? status.text(on: .mac) : nil }

    /// An iPhone uses it. Without this, a link that nobody uses would hide a problem of Tailscale.
    var isUsed: Bool { isOn && status == .ready && lastCall.map { -$0.timeIntervalSinceNow < 7 * 86_400 } == true }

    /// For the iPhone with a link code: iCloud may help only when its Mac is this one.
    func macID() async -> String? { await desk?.macID }

    func start(_ handlers: PhoneLinkHandlers, knows: @escaping @Sendable (String) async -> Bool, log: @escaping @Sendable (String) -> Void) {
        (self.handlers, self.knows, self.log) = (handlers, knows, log)
        guard isOn else { return }
        turn(on: true)
    }

    func set(_ new: Bool) {
        guard new != isOn, isAvailable else { return }
        isOn = new
        if Self.isUsualLibrary { defaults.set(new, forKey: Self.key) }
        log("iCloud: turned \(new ? "on" : "off")")
        turn(on: new)
    }

    /// The person wants to use this Mac. Only this takes the link from another Mac.
    func goOn() {
        Task {
            await desk?.goOn()
            await look()
        }
    }

    private func turn(on: Bool) {
        let before = turning
        turning = Task {
            await before?.value
            if on { await open() } else { await close() }
        }
    }

    private func open() async {
        guard desk == nil, isOn, let rights = CloudRights.ofThisApp, let handlers else { return }
        let folder = library.libraryFolder.appendingPathComponent("CloudLink", isDirectory: true)
        do {
            let link = try CloudKitLink(container: rights.container, reads: .toMac, folder: folder.appendingPathComponent("engine", isDirectory: true))
            let desk = try CloudMacDesk(folder: folder, keys: CloudKeychain(group: rights.keychainGroup), link: link, handlers: handlers, knows: knows, note: log)
            await link.start { await desk.handle($0) }
            (self.link, self.desk) = (link, desk)
            await desk.start()
        } catch {
            log("iCloud: the link could not start: \((error as NSError).domain) \((error as NSError).code)")
            status = .stopped("The app could not write its files. Look at the free space of this Mac, then turn iCloud off and on again.")
            await link?.stop()
            (link, desk) = (nil, nil)
            return
        }
        activity.setHolding(true)
        clocks = [clock { [weak self] in
            await self?.lookOrFetch() ?? 60
        }, clock { [weak self] in
            await self?.sendLibrary()
            return Self.libraryEvery
        }]
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification).merge(with: NotificationCenter.default.publisher(for: .CKAccountChanged)).sink { [weak self] _ in
            Task { @MainActor in await self?.look() }
        }.store(in: &subscriptions)
        library.$recordings.dropFirst().debounce(for: .seconds(5), scheduler: DispatchQueue.main).sink { [weak self] _ in
            Task { @MainActor in await self?.sendLibrary() }
        }.store(in: &subscriptions)
    }

    private func close() async {
        clocks.forEach { $0.cancel() }
        (clocks, subscriptions) = ([], [])
        activity.setHolding(false)
        await desk?.removeAll()
        await link?.stop()
        (desk, link, lastLook, status) = (nil, nil, nil, .starting)
    }

    /// `work` gives back the seconds until the next time.
    private func clock(_ work: @escaping @MainActor () async -> TimeInterval) -> Task<Void, Never> {
        Task {
            while !Task.isCancelled {
                let pause = await work()
                try? await Task.sleep(for: .seconds(pause))
            }
        }
    }

    /// The seconds until the next time.
    private func lookOrFetch() async -> TimeInterval {
        // Without a network at the start, nobody should wait for 15 minutes.
        let isStarting = [.starting, .notReachable, .keychainFailed].contains(status)
        guard !isStarting, let desk, let lastLook, abs(lastLook.timeIntervalSinceNow) < CloudMacDesk.lookEvery else {
            await look()
            return [.starting, .notReachable, .keychainFailed].contains(status) ? 60 : await desk?.pause ?? 60
        }
        await desk.fetch()
        await show(desk)
        return await desk.pause
    }

    private func look() async {
        guard let desk else { return }
        lastLook = .now
        await desk.look()
        await show(desk)
    }

    private func show(_ desk: CloudMacDesk) async {
        let new = await desk.status, last = await desk.lastCall
        guard self.desk === desk else { return } // turned off meanwhile
        if new != status { status = new }
        if lastCall != last { lastCall = last }
    }

    private func sendLibrary() async {
        guard let desk, library.hasLoaded, library.isOpen else { return }
        let root = library.libraryFolder
        await desk.sendLibrary { known in try PhoneSnapshot.make(root: root, imported: ImportedPages(folder: root), known: known) }
        await show(desk)
    }
}
