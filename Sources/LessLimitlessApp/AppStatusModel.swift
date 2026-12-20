import AppKit
import Combine
import Foundation
import PendantKit

/// Gathers what the menu bar icon and the menu need, and turns it into an `AppStatus` with the pure functions in
/// `PendantKit`. It starts work only the app needs without a window: the free disk space read.
@MainActor
final class AppStatusModel: ObservableObject {
    static let diskReadInterval: TimeInterval = 60

    @Published private(set) var status: AppStatus = .outOfRange
    @Published private(set) var freeDiskBytes: Int64 = .max
    @Published private(set) var receipt: ExportReceipt?

    let loginItem = LoginItemController()
    private let client: PendantClient
    private let sync: PendantSyncCoordinator
    private let background: BackgroundSync
    private let library: LibraryController
    private let phone: PhoneLinkController
    private var subscriptions: Set<AnyCancellable> = []
    private var lastDiskRead: Date?
    private var diskTask: Task<Void, Never>?
    private var started = false

    init(client: PendantClient, sync: PendantSyncCoordinator, background: BackgroundSync, library: LibraryController, phone: PhoneLinkController) {
        self.client = client
        self.sync = sync
        self.background = background
        self.library = library
        self.phone = phone
    }

    /// Safe to call more than once.
    func start() {
        guard !started else { return }
        started = true
        let changes: [AnyPublisher<Void, Never>] = [
            client.objectWillChange.eraseToAnyPublisher(),
            sync.objectWillChange.eraseToAnyPublisher(),
            background.objectWillChange.eraseToAnyPublisher(),
            phone.objectWillChange.eraseToAnyPublisher(),
            $freeDiskBytes.map { _ in () }.eraseToAnyPublisher()
        ]
        // `objectWillChange` fires before the value changes, so recompute on the next turn of the main queue.
        Publishers.MergeMany(changes).receive(on: DispatchQueue.main).sink { [weak self] _ in self?.recompute() }
            .store(in: &subscriptions)
        // Any menu opening (this one included) re-reads the SecondBrain receipt and the login item status.
        NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.menuOpened() } }
            .store(in: &subscriptions)
        recompute()
        refreshDisk()
        diskTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.diskReadInterval))
                self?.refreshDisk()
            }
        }
    }

    /// Called when the menu opens. The SecondBrain receipt is read now, not on a timer.
    func menuOpened() {
        receipt = ExportReceipt.read(in: library.libraryFolder)
        loginItem.refresh()
        recompute()
        refreshDisk()
    }

    var input: AppStatusInput {
        AppStatusInput(
            connection: client.state,
            isSyncing: sync.isSyncing,
            isWaiting: client.isWaitingForPendant,
            needsPairingReset: client.needsPairingReset,
            vaultError: client.pageVaultError,
            freeDiskBytes: freeDiskBytes,
            lastProblem: background.lastProblem,
            isSetUp: client.hasRememberedPendant,
            isStopped: client.isStopped,
            phone: phone.collector == .iPhone ? phone.phoneStatus : nil
        )
    }

    private func recompute() {
        let next = AppStatus.current(input)
        if next != status { status = next }
    }

    private func setFreeDisk(_ bytes: Int64) { freeDiskBytes = bytes }

    /// Free space on the volume of the library folder, read off the main thread, at most once a minute.
    private func refreshDisk() {
        let now = Date()
        guard RefreshGate.isDue(now: now, last: lastDiskRead, interval: Self.diskReadInterval) else { return }
        lastDiskRead = now
        let folder = library.libraryFolder
        Task.detached(priority: .utility) { [weak self] in
            // `FreeDisk` reads through a new URL each time: one URL value keeps the first number it read.
            guard let bytes = FreeDisk.bytes(at: folder) else { return }
            await self?.setFreeDisk(bytes)
        }
    }
}
