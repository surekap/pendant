import Synchronization
import Combine
import CoreBluetooth
import Domain
import Foundation

public struct PendantCandidate: Identifiable, Hashable, Sendable {
    public let id: UUID
    public let name: String
    public let rssi: Int

    public init(id: UUID, name: String, rssi: Int) {
        self.id = id
        self.name = name
        self.rssi = rssi
    }
}

public enum PendantClientState: String, Sendable {
    case disabled
    case bluetoothUnavailable
    case unauthorized
    case disconnected
    case scanning
    case connecting
    case discoveringServices
    case ready
}

/// CoreBluetooth transport with a serial receive queue for the non-destructive protocol subset.
/// Bluetooth is initialized only after `enable()` so permission is deferred.
@MainActor
public final class PendantClient: NSObject, ObservableObject {
    @Published public private(set) var state: PendantClientState = .disabled
    @Published public private(set) var candidates: [PendantCandidate] = []
    @Published public private(set) var connectedName: String?
    @Published public private(set) var batteryPercent: Int?
    @Published public private(set) var lastEvent = "Bluetooth is disabled"
    /// True when the last connection failed because the Mac and the pendant disagree about their pairing,
    /// for example after the pendant was reset. Only removing the pendant under System Settings > Bluetooth
    /// fixes it; an app cannot remove a pairing itself.
    @Published public private(set) var needsPairingReset = false
    /// iOS only: the remembered Pendant is not known to the system, so the person must add it again. The list of the system
    /// may be empty for a moment after a restart of the iPhone: `reconnectIfNeeded()`, `enable()` and the next change of
    /// Bluetooth look again, and a Pendant that is found clears this.
    @Published public private(set) var needsAddingAgain = false
    @Published public private(set) var lastPayloadByteCount: Int?
    public private(set) var storedPageCount = 0
    /// The pendant's own report: pages used, and whether it is listening or recording.
    @Published public private(set) var deviceStatus: PendantDeviceStatus?
    /// When the Pendant last answered with its state, also when nothing in it was new. Only this proves that the link works.
    public private(set) var lastStatusAnswer: Date?
    /// Pages received since the current sync began, and how many of them were not already stored.
    public private(set) var syncPagesReceived = 0
    public private(set) var syncPagesNew = 0
    /// Pages the pendant sent flagged as unreadable (no data, error code set) during this sync. They are skipped,
    /// not counted as failures. Freeing stops before such a page, unless an earlier read stored it.
    public private(set) var syncPagesFlagged = 0
    /// Pages that the pendant freed in this sync. They are not among its pages in use any more.
    public private(set) var syncPagesFreed = 0
    /// Told about every checkpoint, also one that sent no command.
    public var onCheckpoint: ((PendantCheckpoint) -> Void)?
    /// Told when the pendant shows, outside of a checkpoint, that a command did not do what it was asked, also an earlier one.
    public var onWrongFreeing: (() -> Void)?
    /// Encrypted pages received by the latest sync. They stay on the pendant. Reset when the next sync starts,
    /// not when this one ends, so the app can read it afterwards.
    @Published public private(set) var encryptedPagesInLastSync = 0
    /// Pages of this sync that are saved but could not be read as a page.
    private var unreadPagesInSync = 0
    /// How the latest sync that really ran ended. Nil until one has. It is not cleared when a sync begins, so a
    /// reader that needs the outcome of one particular sync must use what `syncStoredPages` returns.
    @Published public private(set) var lastOutcome: SyncOutcome?
    @Published public private(set) var lastCleanup: String?
    private var history: PendantSyncHistory?
    private var syncing = false
    private var livePages = LivePageWindow()
    @Published public private(set) var checkingLivePages = false
    private var report: PendantSyncReport?
    private var syncStarted = 0.0
    private var storageSample: (time: Double, total: Int, used: Int)?
    @Published public private(set) var pageVaultError: String?
    private var pageStoreFailureCount = 0
    private var connection = ConnectionRead<CBPeripheral>()
    private var connectedPeripheral: CBPeripheral? { connection.peripheral }
    /// The state of the read that runs.
    private var read: PendantRead {
        get { connection.read }
        _modify { yield &connection.read }
    }
    /// Set at each sync with freeing on, when freeing cannot go on by itself. For the screen.
    @Published public private(set) var freeingBlock: FreeingBlock?
    /// True once no new page has arrived for `idleThreshold`, suggesting the pendant has
    /// finished streaming its stored backlog. The device sends no explicit "done" signal.
    @Published public private(set) var isSyncIdle = false

    public var onPayload: ((Data) -> Void)?
    /// Runs directly after a page was stored, in a sync and between two. A page that was stored before also counts. Only live
    /// audio uses it: what it does has no effect on the read or on the freeing.
    public var onStoredPage: ((PendantPageIngestion) -> Void)?

    private nonisolated static let rememberedPeripheralKey = "LessLimitless.rememberedPeripheral"
    private let defaults: UserDefaults
    // The main actor selects the active characteristic. Late callbacks from an old
    // connection must never contribute fragments to a new page with the same index.
    private nonisolated let fragments = Mutex((source: Optional<ObjectIdentifier>.none, buffer: FragmentBuffer()))
    /// Complete messages that were received but not handled yet, for example because the disk is slow. Counted on the
    /// Bluetooth queue, so that a message that still waits for the main actor is in it too.
    private nonisolated let unhandledMessages = Mutex(0)
    private let bluetoothQueue = DispatchQueue(label: "\(AppIdentity.bundleIdentifier).bluetooth", qos: .userInitiated)
    private var transfer = PendantTransferMetrics()
    private var lastProgress = -Double.infinity
    private var central: CBCentralManager?
    private var discovered: [UUID: CBPeripheral] = [:]
    private var controlCharacteristic: CBCharacteristic?
    private var dataCharacteristic: CBCharacteristic?
    private var batteryCharacteristic: CBCharacteristic?
    private var dataNotificationsReady = false
    private var bootstrapSent = false
    private var bootstrapWriteSucceeded = false
    private var bootstrapEncryptionRetryCount = 0
    // Bonding needs the user to accept macOS's pairing prompt, so retries are spaced
    // out (see `bootstrapRetryDelay`) to cover roughly half a minute.
    private static let maximumBootstrapEncryptionRetries = 15
    private static let bootstrapRetryDelay: Duration = .seconds(2)
    private var outboundQueue: [Data] = []
    private var writeInFlight = false
    private var messageIndex: UInt32 = 0
    private var pageIngestor: PendantPageIngestor? { vaultOpener.vault }
    private let vaultOpener = VaultOpener {
        let library = AppIdentity.libraryRoot()
        return try PendantPageIngestor(rootURL: library.appendingPathComponent("RawPageVault", isDirectory: true),
                                       idStore: PendantIDStore(folder: library))
    }
    static let vaultOpenProblem = "The stored pages on this Mac could not be opened, so nothing is copied from the Pendant. The next sync tries again."
    private var idleDetectionTask: Task<Void, Never>?
    private static let idleThreshold: TimeInterval = 3
    private var enabled = false
    private var reconnectPolicy = ReconnectPolicy()
    private var connectionPlan = ConnectionPlan.current
    private let restoreIdentifier: String?
    /// What iOS gave back when it started the app again. Used when Bluetooth is on, because nothing may be sent before.
    private var restoredPeripherals: [CBPeripheral] = []
    /// The link was already open when this process started, so notifications may be on already.
    private var linkIsRestored = false
    private var bluetoothIsOn = false
    /// The connection request that is open, and the wait that the system was asked for.
    private var request: (made: ContinuousClock.Instant, delay: TimeInterval?)?
    private var linkOpenSince: ContinuousClock.Instant?
    #if os(iOS)
    private var pauseHold: PauseHold?
    /// Which wait is running. A late expiry of an old pause must not end a newer one.
    private var pauseNumber = 0
    #endif
    private var readySince: ContinuousClock.Instant?
    private var retryTask: Task<Void, Never>?
    private var stableReadyTask: Task<Void, Never>?
    /// True while the client waits out a delay before it tries the remembered pendant again.
    @Published public private(set) var isRetryPending = false
    private var readyTimeLimitTask: Task<Void, Never>?
    /// True from the moment a connection request is open until `didConnect` or until the attempt ends.
    /// macOS keeps the request open until the pendant is in range.
    @Published public private(set) var isWaitingForPendant = false

    /// The user pressed Disconnect (or the pairing failed), so nothing connects until the user starts again.
    public var isStopped: Bool { reconnectPolicy.isStopped }

    public var hasRememberedPendant: Bool { rememberedIdentifier != nil }

    private var rememberedIdentifier: UUID? { Self.rememberedPendant(in: defaults) }

    /// The Bluetooth ID of the Pendant on this device. The iPhone app must never take it for another accessory.
    public nonisolated static func rememberedPendant(in defaults: UserDefaults) -> UUID? {
        defaults.string(forKey: rememberedPeripheralKey).flatMap(UUID.init(uuidString:))
    }

    /// With a `restoreIdentifier`, iOS can start the app again for the Pendant. For that, make the client at every launch,
    /// also in the background, and call `enableIfRemembered`. Use one client for each identifier. The Mac ignores it.
    public init(defaults: UserDefaults = .standard, restoreIdentifier: String? = nil) {
        self.defaults = defaults
        self.restoreIdentifier = restoreIdentifier
        super.init()
    }

    public func enable() {
        guard !enabled else {
            if central?.state == .poweredOn { scan() }
            return
        }
        _ = reconnectPolicy.handle(.userStarted)
        enabled = true
        Task { await openVault() }
        state = .disconnected
        lastEvent = "Starting Bluetooth"
        bluetoothIsOn = false
        #if os(iOS)
        if let restoreIdentifier {
            // Two managers with one identifier are not allowed, so a second start uses the first manager.
            if let central {
                bluetoothStateChanged(central)
            } else {
                central = CBCentralManager(delegate: self, queue: bluetoothQueue,
                                           options: [CBCentralManagerOptionRestoreIdentifierKey: restoreIdentifier])
            }
            return
        }
        #endif
        central = CBCentralManager(delegate: self, queue: bluetoothQueue)
    }

    /// For a Pendant that the system's accessory picker added. Remembers it and connects without a scan.
    /// It clears a stop, like every request of the user. Again for the same Pendant, it keeps the link.
    public func adopt(_ peripheral: UUID) {
        defaults.set(peripheral.uuidString, forKey: Self.rememberedPeripheralKey)
        needsAddingAgain = false
        switch ConnectionPlan.adopt(peripheral, linkedTo: connectedPeripheral?.identifier, delayed: request?.delay != nil,
                                    enabled: enabled, poweredOn: bluetoothIsOn) {
        case .startBluetooth:
            enable()
        case .waitForBluetooth:
            _ = reconnectPolicy.handle(.userStarted)
        case .keepLink:
            break
        case .connect(let droppingOldLink):
            cancelRetry()
            _ = reconnectPolicy.handle(.userStarted)
            if droppingOldLink, let connectedPeripheral {
                central?.cancelPeripheralConnection(connectedPeripheral)
                clearConnection()
            }
            state = .disconnected
            connectAutomatically()
        }
    }

    /// Called at launch: turns Bluetooth on only when a pendant was paired before.
    public func enableIfRemembered() {
        guard !enabled, hasRememberedPendant else { return }
        enable()
    }

    /// Called when the Mac wakes. A link or an open request may have died while it slept.
    /// On iOS, call it when the app opens and when iOS wakes it.
    public func reconnectIfNeeded() {
        guard !reconnectPolicy.tryingOnce else { return }
        reconnect()
    }

    /// Only a deliberate button press can override a pairing stop.
    @discardableResult
    public func tryReconnectingOnce() -> Bool {
        guard enabled, central?.state == .poweredOn, hasRememberedPendant,
              state != .ready, reconnectPolicy.tryOnce() else { return false }
        needsPairingReset = false
        reconnect()
        if needsAddingAgain { send(.pairingFailed) }
        return true
    }

    private func reconnect() {
        guard enabled, let central, central.state == .poweredOn,
              hasRememberedPendant, !reconnectPolicy.isStopped else { return }
        guard state != .ready else { return }
        if state == .discoveringServices, !connectionPlan.isStalled(openFor: linkOpenSince.map { .now - $0 }) { return }
        if isWaitingForPendant, let connectedPeripheral,
           connectionPlan.keepsRequest(link: Self.link(of: connectedPeripheral), delayed: request?.delay != nil) { return }
        cancelRetry()
        if let connectedPeripheral { central.cancelPeripheralConnection(connectedPeripheral) }
        clearConnection()
        state = .disconnected
        connectAutomatically()
    }

    public func disable() {
        enabled = false
        cancelRetry()
        _ = reconnectPolicy.handle(.userStopped)
        central?.stopScan()
        if let connectedPeripheral { central?.cancelPeripheralConnection(connectedPeripheral) }
        clearConnection()
        if let central { letGoOfRestored(central) }
        candidates = []
        state = .disabled
        lastEvent = "Bluetooth is disabled"
    }

    /// A scan is not a user start: it never clears a stop. While scanning, the remembered pendant is
    /// connected to when it appears, unless the user stopped.
    public func scan() {
        guard enabled, let central, central.state == .poweredOn else { return }
        guard connectionPlan.mayScan else {
            if bluetoothIsOn { resumeAfterBluetoothOn() }
            return
        }
        cancelRetry()
        if isWaitingForPendant || state == .connecting {
            // Cancel the open automatic request first.
            if let connectedPeripheral { central.cancelPeripheralConnection(connectedPeripheral) }
            clearConnection()
        }
        candidates = []
        discovered = [:]
        state = .scanning
        needsPairingReset = false
        lastEvent = "Scanning for pendants"
        central.scanForPeripherals(
            withServices: [CBUUID(string: PendantUUIDs.audioService)],
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )
    }

    /// The user's own request. It clears a stop, then connects. The automatic path is `connectAutomatically`.
    public func connect(to identifier: UUID) {
        guard state == .scanning || state == .disconnected else {
            lastEvent = "A pendant connection is already in progress"
            return
        }
        guard enabled, let central, central.state == .poweredOn else { return }
        guard discovered[identifier] != nil
                || !central.retrievePeripherals(withIdentifiers: [identifier]).isEmpty else {
            lastEvent = "That pendant is no longer available; scan again"
            return
        }
        cancelRetry()
        // The action it returns is ignored: this call makes the connection itself.
        _ = reconnectPolicy.handle(.userStarted)
        startConnection(to: identifier)
    }

    /// Connects to the remembered pendant without a click. Does not touch the policy.
    private func connectAutomatically(startDelay: TimeInterval? = nil) {
        guard enabled, let central, central.state == .poweredOn,
              !reconnectPolicy.isStopped,
              state == .disconnected || state == .scanning else { return }
        let remembered = rememberedIdentifier
        if let remembered, discovered[remembered] == nil,
           let peripheral = central.retrievePeripherals(withIdentifiers: [remembered]).first {
            discovered[remembered] = peripheral
            candidates = [PendantCandidate(
                id: remembered,
                name: peripheral.name ?? "Remembered Pendant",
                rssi: 0
            )]
        }
        switch connectionPlan.automaticStep(remembered: remembered != nil, known: remembered.map { discovered[$0] != nil } ?? false,
                                            stopped: reconnectPolicy.isStopped) {
        case .connect:
            if let remembered { startConnection(to: remembered, startDelay: startDelay) }
        case .scan:
            // Not known to this Mac right now: scan, and connect when it is discovered.
            if state != .scanning { scan() }
        case .askToAdd(let again):
            needsAddingAgain = again
            lastEvent = again ? "The Pendant is not known to this device. Add it again." : "Add your Pendant"
        case .nothing:
            break
        }
    }

    private func startConnection(to identifier: UUID, startDelay: TimeInterval? = nil) {
        guard let central, let peripheral = discovered[identifier]
                ?? central.retrievePeripherals(withIdentifiers: [identifier]).first else { return }
        beginAttempt(with: peripheral)
        state = .connecting
        isWaitingForPendant = true
        request = (.now, startDelay)
        lastEvent = "Connecting to \(peripheral.name ?? "Pendant")"
        central.connect(peripheral, options: startDelay.map { [CBConnectPeripheralOptionStartDelayKey: NSNumber(value: $0)] })
    }

    private func beginAttempt(with peripheral: CBPeripheral) {
        cancelRetry()
        Task { await openVault() } // again, if it failed before
        bootstrapEncryptionRetryCount = 0
        pageStoreFailureCount = 0
        // `pageVaultError` stays: a new attempt does not fix a full disk. A saved page or a good sync clears it.
        central?.stopScan()
        // A read that still ends must not free anything over this new connection.
        connection.begin(with: peripheral)
        peripheral.delegate = self
        needsPairingReset = false
        needsAddingAgain = false
    }

    private static func link(of peripheral: CBPeripheral) -> ConnectionPlan.Link {
        switch peripheral.state {
        case .connected: .connected
        case .connecting: .connecting
        default: .disconnected
        }
    }

    /// Continues with what iOS gave back. The caller then connects to the remembered pendant, if no link is open.
    private func continueRestored(_ peripherals: [CBPeripheral]) {
        for peripheral in peripherals {
            switch ConnectionPlan.restored(id: peripheral.identifier, link: Self.link(of: peripheral),
                                           remembered: reconnectPolicy.isStopped ? nil : rememberedIdentifier) {
            case .findServices:
                beginAttempt(with: peripheral)
                linkIsRestored = true
                linkOpened(peripheral)
            case .request:
                discovered[peripheral.identifier] = peripheral
            case .letGo:
                central?.cancelPeripheralConnection(peripheral)
            }
        }
    }

    private func linkOpened(_ peripheral: CBPeripheral) {
        isWaitingForPendant = false
        request = nil
        linkOpenSince = .now
        connectionPlan.linkOpened()
        startReadyTimeLimit(for: peripheral)
        connectedName = peripheral.name ?? "Pendant"
        state = .discoveringServices
        lastEvent = "Discovering pendant services"
        peripheral.discoverServices([
            CBUUID(string: PendantUUIDs.audioService),
            CBUUID(string: PendantUUIDs.batteryService)
        ])
    }

    private func cancelRetry() {
        retryTask?.cancel()
        retryTask = nil
        isRetryPending = false
        #if os(iOS)
        pauseHold?.end()
        pauseHold = nil
        #endif
    }

    #if os(iOS)
    /// iOS wants to suspend the app before the pause is over.
    private func pauseExpired(_ number: Int) {
        guard number == pauseNumber else { return }
        endRetryWait()
    }
    #endif

    /// The wait before a retry is over. Also called when iOS wants to suspend the app before that.
    private func endRetryWait() {
        guard isRetryPending else { return }
        isRetryPending = false
        #if os(iOS)
        // The app is kept running until the request is made.
        let hold = pauseHold
        pauseHold = nil
        defer { hold?.end() }
        #endif
        connectAutomatically()
    }

    private func apply(_ action: ReconnectPolicy.Action) {
        cancelRetry()
        guard enabled, case .connect(let delay) = action else { return }
        let wait: TimeInterval
        switch connectionPlan.retry(after: delay) {
        case .request(let startDelay):
            connectAutomatically(startDelay: startDelay)
            return
        case .timer(let seconds), .pause(let seconds):
            wait = seconds
        }
        isRetryPending = true
        #if os(iOS)
        pauseNumber += 1
        let number = pauseNumber
        pauseHold = PauseHold(atMost: wait + 5) { [weak self] in self?.pauseExpired(number) }
        #endif
        retryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled, let self else { return }
            self.retryTask = nil
            self.endRetryWait()
        }
    }

    /// Works while connected, while a request waits for the pendant, and during a retry delay.
    public func disconnect() {
        cancelRetry()
        _ = reconnectPolicy.handle(.userStopped)
        if let connectedPeripheral { central?.cancelPeripheralConnection(connectedPeripheral) }
        // A cancelled pending request may send no callback, so clear it here.
        let hadConnection = connectedPeripheral != nil
        clearConnection()
        if state == .scanning { central?.stopScan() }
        if enabled, hadConnection || state == .scanning || state == .connecting || state == .discoveringServices || state == .ready {
            state = .disconnected
            lastEvent = "Disconnected"
        }
    }

    /// Resets the idle countdown; call whenever a page arrives or a sync begins.
    private func restartIdleDetection() {
        if isSyncIdle { isSyncIdle = false }
        idleDetectionTask?.cancel()
        idleDetectionTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.idleThreshold * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.isSyncIdle = true
        }
    }

    /// Sent when the user forgets the pendant.
    public let didForget = PassthroughSubject<Void, Never>()

    public func forgetPendant() {
        disconnect()
        defaults.removeObject(forKey: Self.rememberedPeripheralKey)
        // The old pairing problem and vault error belong to the pendant that is gone.
        needsPairingReset = false
        needsAddingAgain = false
        pageVaultError = nil
        lastEvent = "Forgot remembered pendant"
        didForget.send()
    }

    /// Opens the local vault if it is not open. Called at launch, at every connection and before every sync, so a start
    /// that failed is tried again.
    @discardableResult
    private func openVault() async -> PendantPageIngestor? {
        if let pageIngestor { return pageIngestor }
        guard let ingestor = await vaultOpener.open() else {
            pageVaultError = Self.vaultOpenProblem
            return nil
        }
        if pageVaultError == Self.vaultOpenProblem { pageVaultError = nil }
        if history == nil {
            history = PendantSyncHistory(root: AppIdentity.libraryRoot().appendingPathComponent("RawPageVault", isDirectory: true))
            await refreshStoredPageCount()
        }
        return ingestor
    }

    public func requestDeviceInfo() { send(.getDeviceInfo) }
    public func requestDeviceStatus() { send(.getDeviceStatus) }

    public func synchronizeClock(date: Date = Date()) {
        send(.setCurrentTime(millisecondsSince1970: Int64(date.timeIntervalSince1970 * 1_000)))
    }

    /// Starts a read-only batch transfer. It does not ACK or erase device data.
    public func requestStoredPages() {
        send(.downloadFlashPages(batch: true, realTime: false))
    }

    /// Snapshot the batch before optional cleanup, so pages recorded while waiting for
    /// status cannot change its counts or extend the request to free storage.
    /// `outcome` is nil only when no sync ran: the pendant was not ready, one was already running, the vault could not
    /// open, the Pendant ID could not be settled, or the link changed before the read began. Otherwise it
    /// belongs to this very call, and is also stored in `lastOutcome`.
    /// `mayFree` gets the name of a page and the SHA-256 (small hex letters) of its bytes, which were just read from the disk.
    /// It is asked for each page before anything is freed, two times, so it must be fast and change nothing. Pages are freed
    /// from the oldest one on, up to the first page that `mayFree` refuses. Without it nothing is freed.
    public func syncStoredPages(
        freeAfterSync: @escaping @MainActor () -> Bool,
        mayFree: @escaping @MainActor (_ page: PendantPageIdentity, _ rawPageHash: String) -> Bool = { _, _ in false }
    ) async -> (details: String, outcome: SyncOutcome?) {
        let read = await syncStoredPages(.sync(freeAfterSync: freeAfterSync, mayFree: mayFree, checkpoints: nil))
        return (read.details, read.outcome)
    }

    /// The same, and it also frees pages while the read goes on (a checkpoint), so that a lost connection costs only a short
    /// time. `checkpoints` is asked before each one. Use it only after `testFreeingDuringRead` went as asked.
    public func syncStoredPages(
        freeAfterSync: @escaping @MainActor () -> Bool,
        mayFree: @escaping @MainActor (_ page: PendantPageIdentity, _ rawPageHash: String) -> Bool,
        checkpoints: @escaping @MainActor () -> Bool
    ) async -> (details: String, outcome: SyncOutcome?) {
        let read = await syncStoredPages(.sync(freeAfterSync: freeAfterSync, mayFree: mayFree, checkpoints: checkpoints))
        return (read.details, read.outcome)
    }

    /// The first use of a checkpoint on a real pendant. It reads the pendant, and frees exactly its `pages` oldest pages while
    /// the read goes on. It went as asked only when exactly these are gone and the next pages arrive in order, without a gap.
    /// The rest of the read copies pages and frees nothing.
    public func testFreeingDuringRead(
        pages: Int, mayFree: @escaping @MainActor (_ page: PendantPageIdentity, _ rawPageHash: String) -> Bool
    ) async -> FreeingTestResult {
        let read = await syncStoredPages(.test(duringReadPages: pages, mayFree: mayFree))
        let check = read.run?.testCheck
        return FreeingTestResult(askedThrough: check?.requestedThrough.map(Int.init) ?? 0, check: check,
                                 details: read.run == nil ? read.details : "Reason: \(CheckpointRun.tooFewPages).",
                                 nextPagesArrived: read.run?.testPassed ?? false)
    }

    /// Reads the pendant, and then frees exactly the pages up to and including `index`, or nothing. It refuses an index that is
    /// not one of the pages that were checked from the oldest one on, and every rule of a normal sync holds too.
    /// For the first use on a real pendant, and to end a stop (`FreeingBlock.stopped`).
    public func testFreeing(
        through index: Int, mayFree: @escaping @MainActor (_ page: PendantPageIdentity, _ rawPageHash: String) -> Bool
    ) async -> FreeingTestResult {
        let read = await syncStoredPages(.test(through: index, mayFree: mayFree))
        return FreeingTestResult(askedThrough: index, check: read.check, details: read.details)
    }

    /// A person accepts that two different pages have the same number. Both stay in the vault (`released-pages`), and the pages
    /// can be freed again. Returns how many pages waited.
    public func releaseConflictingPages() async throws -> Int {
        guard let ingestor = await openVault() else { throw PendantPageLedgerError.invalidLedger }
        return try await ingestor.releaseConflictingPages()
    }

    private func syncStoredPages(_ wanted: ReadRequest) async
        -> (details: String, outcome: SyncOutcome?, check: PendantStorageCheck?, run: CheckpointRun?) {
        var run: CheckpointRun?
        let request = wanted.atEnd, freeAfterSync = request.isWanted
        var check: PendantStorageCheck?
        guard state == .ready, let device = connectedPeripheral?.identifier, let source = dataCharacteristic,
              !syncing else { return ("Pendant unavailable or already syncing.", nil, check, run) }
        syncing = true
        defer { syncing = false }
        guard let ingestor = await openVault() else { return (Self.vaultOpenProblem, nil, check, run) }
        let pendantID: String
        do {
            pendantID = try await ingestor.pendantID(connected: device.uuidString)
        } catch {
            let problem = PageStoreFailure.idMessage(error)
            pageVaultError = problem
            return (problem, nil, check, run)
        }
        if PageStoreFailure.isIDMessage(pageVaultError) { pageVaultError = nil }
        guard state == .ready, dataCharacteristic === source else { return ("Sync interrupted.", nil, check, run) }
        let started = Date()
        let startTime = ProcessInfo.processInfo.systemUptime
        lastCleanup = nil
        connection.startSync()
        if !freeAfterSync() { freeingBlock = nil }
        syncPagesReceived = 0
        syncPagesNew = 0
        syncPagesFreed = 0
        syncPagesFlagged = 0
        encryptedPagesInLastSync = 0
        unreadPagesInSync = 0
        transfer = PendantTransferMetrics()
        lastProgress = -.infinity
        objectWillChange.send()
        defer { objectWillChange.send() }
        // The history compares the page numbers of one pendant from sync to sync, so it needs the fixed ID too.
        var result = PendantSyncReport(device: UUID(uuidString: pendantID) ?? device, started: started)
        let live = wanted.needsWholeRead ? nil : await verifiedLivePlan(pendantID: pendantID, source: source, since: startTime, cleanupEnabled: freeAfterSync)
        let plan = live?.plan
        guard state == .ready, dataCharacteristic === source, !Task.isCancelled else {
            return ("Sync interrupted.", finishOutcome(for: result, batchNeeded: true, batchRan: false, planTarget: nil, freeing: freeAfterSync()), check, run)
        }
        let batchNeeded = plan == nil || plan?.outstanding != nil
        var batchRan = false
        if let live, let plan {
            syncStarted = startTime
            result.verifiedLivePages = plan.verified.count
            result.outstandingPage = plan.outstanding
            result.finish = "verifiedLive"
            result.target = plan.verified.count
            result.oldestFlashPage = plan.verified.lowerBound
            result.newestFlashPage = plan.outstanding ?? plan.verified.upperBound
            read.use(plan, records: live.records)
            if freeAfterSync() {
                result.storage = await checkCleanup(source: source, coverage: live.coverage, request: request)
                check = result.storage
                if let through = result.storage.requestedThrough { livePages.drop(through: Int(through)) }
                if dataCharacteristic === source { lastCleanup = result.cleanupText }
            }
        }
        // Batch mode cannot seek. After acknowledging a verified prefix, read
        // whatever remains, even if cleanup was not confirmed. Never ACK twice.
        if (plan == nil || plan?.outstanding != nil), state == .ready,
           dataCharacteristic === source, !Task.isCancelled {
            if plan == nil { livePages.reset() }
            batchRan = true
            // What the plan verified says nothing about which pages this read brings.
            read.begin(countsForFreeing: plan == nil)
            result.finish = "disconnected"
            syncStarted = ProcessInfo.processInfo.systemUptime
            report = result
            requestDeviceStatus()
            requestStoredPages()
            restartIdleDetection()
            // A listening pendant keeps sending, so quiet alone may never come: also stop once every page it
            // held at the start has arrived, soon after the last one if some are lost, or after a hard time limit.
            // Pages written meanwhile stay in the vault and are imported by the next sync.
            let end = await readLoop(wanted, countsForFreeing: plan == nil, source: source, vault: ingestor).run()
            run = end.run
            if let done = end.finish {
                report?.finish = String(describing: done)
                if done == .timedOut { lastEvent = "Stopped reading after a long time; the rest stays on the Pendant" }
            }
            guard let batch = report else {
                return ("Sync interrupted.", finishOutcome(for: result, batchNeeded: true, batchRan: true, planTarget: nil, freeing: freeAfterSync()), check, run)
            }
            report = nil
            result = batch
            if plan == nil { result.target = read.gate.targetPages }
            if read.coverage.range != nil { result.missing = read.coverage.missing.count }
        }
        // A plan with an outstanding page still had a read to do. If the link dropped first, say so, not "verifiedLive".
        if batchNeeded && !batchRan { result.finish = "disconnected" }
        if Task.isCancelled { result.finish = "cancelled" }
        result.duration = ProcessInfo.processInfo.systemUptime - startTime
        result.received = syncPagesReceived
        result.newlyStored = syncPagesNew
        result.flagged = syncPagesFlagged
        result.savedUnread = unreadPagesInSync
        result.pagesPerSecond = transfer.pagesPerSecond
        result.averageIngestMilliseconds = transfer.averageIngestMilliseconds
        if wanted.during != nil { result.freedDuringRead = run?.freed ?? 0 }
        if plan == nil, freeAfterSync() {
            livePages.reset()
            result.storage = await checkCleanup(source: source, coverage: read.coverage, request: request)
            check = result.storage
            if dataCharacteristic === source { lastCleanup = result.cleanupText }
        }
        // Taken before the history is written, so pages that arrive meanwhile are not counted in this outcome.
        let outcome = finishOutcome(for: result, batchNeeded: batchNeeded, batchRan: batchRan, planTarget: plan?.verified.count, freeing: freeAfterSync())
        guard let history else { return (result.summary + " Sync history unavailable.", outcome, check, run) }
        do { return (try await history.append(result).summary, outcome, check, run) }
        catch { return (result.summary + " Could not save sync history.", outcome, check, run) }
    }

    /// Turns the report of the sync that just ended into its outcome, and keeps it as `lastOutcome`.
    /// The decisions are in `SyncOutcome.init(_: SyncReadEnd)`; this only gathers the facts.
    private func finishOutcome(for result: PendantSyncReport, batchNeeded: Bool, batchRan: Bool,
                               planTarget: Int?, freeing: Bool) -> SyncOutcome {
        let outcome = SyncOutcome(SyncReadEnd(
            reportFinish: result.finish,
            batchNeeded: batchNeeded,
            batchRan: batchRan,
            batchTarget: batchRan ? read.gate.targetPages : nil,
            planTarget: planTarget,
            pagesReceived: syncPagesReceived + syncPagesFlagged,
            // A status from this sync only: older samples say nothing about what the pendant holds now.
            statusArrived: batchRan && (storageSample.map { $0.time >= syncStarted } ?? false),
            failures: result.failures,
            missing: result.missing ?? 0,
            encrypted: encryptedPagesInLastSync,
            freedPages: (result.storage.reduction ?? 0) + (result.freedDuringRead ?? 0),
            freeingEnabled: freeing,
            reachedEnd: batchRan && read.coverage.range != nil ? read.coverage.hasReachedEnd : nil,
            oldestPageMissing: result.storage.oldestPageMissing,
            unreadable: unreadPagesInSync,
            freedDuringRead: result.freedDuringRead ?? 0
        ))
        lastOutcome = outcome
        // The folder is read here, one time for each sync. If it cannot be read, the cleanup text says so.
        pageVaultError = PageStoreFailure.messageAfterSync(
            pageVaultError, succeeded: outcome.succeeded, pagesWait: pageIngestor.map { try? $0.hasConflictingPages() } ?? false)
        return outcome
    }

    /// A status from before this sync, even if its count matches, cannot establish
    /// which flash pages the pendant still holds. On any uncertainty use batch mode.
    /// The coverage holds the pages whose bytes were verified here, for the limit of the cleanup.
    private func verifiedLivePlan(pendantID: String, source: CBCharacteristic, since start: Double,
                                  cleanupEnabled: @MainActor () -> Bool) async -> (plan: LivePagePlan, coverage: PageCoverage, records: [PendantPageRecord])? {
        guard !livePages.records.isEmpty, let pageIngestor else { return nil }
        checkingLivePages = true
        defer { checkingLivePages = false }
        guard send(.getDeviceStatus) else { return nil }
        while (storageSample?.time ?? 0) <= start {
            guard !Task.isCancelled, dataCharacteristic === source, state == .ready,
                  ProcessInfo.processInfo.systemUptime - start < 2 else { return nil }
            try? await Task.sleep(for: .milliseconds(25))
        }
        guard let status = deviceStatus,
              let plan = livePages.plan(status: status, device: pendantID, cleanupEnabled: cleanupEnabled()) else { return nil }
        let generation = livePages.generation
        let records = livePages.records
        guard await pageIngestor.verifyLivePages(records),
              state == .ready, dataCharacteristic === source, !Task.isCancelled,
              livePages.generation == generation, let fresh = deviceStatus,
              fresh.totalPages == status.totalPages,
              livePages.plan(status: fresh, device: pendantID, cleanupEnabled: cleanupEnabled()) == plan,
              pageIngestor.stillStored(records) else { return nil }
        return (plan, plan.coverage(of: records), records)
    }

    /// Re-reads how many pages the vault holds, e.g. after a recording and its pages were deleted.
    public func refreshStoredPageCount() async {
        if let ingestor = pageIngestor {
            let count = await ingestor.recordCount()
            objectWillChange.send()
            storedPageCount = count
        }
    }

    /// The steps are in `ReadLoop` and `CheckpointRun`. This only gives them the facts of the read and the connection.
    private func readLoop(_ request: ReadRequest, countsForFreeing: Bool, source: CBCharacteristic, vault: PendantPageIngestor) -> ReadLoop {
        ReadLoop(
            link: BluetoothLink(client: self, source: source), vault: vault, request: request, countsForFreeing: countsForFreeing,
            read: { self.read }, change: { $0(&self.read) }, elapsed: { ProcessInfo.processInfo.systemUptime - self.syncStarted },
            received: { (self.syncPagesReceived + self.syncPagesFlagged, self.isSyncIdle, self.unhandledMessages.withLock { $0 }) },
            checkpointEnded: { checkpoint, freed in
                self.restartIdleDetection()
                self.syncPagesFreed += freed
                if vault.freeingStop.isSet { self.freeingBlock = .stopped } else if self.freeingBlock == .stopped { self.freeingBlock = nil }
                self.onCheckpoint?(checkpoint)
            }
        )
    }

    /// The steps are in `FreeingRun`. This only gives it the facts of the read and the connection.
    private func checkCleanup(source: CBCharacteristic, coverage: PageCoverage, request: FreeingRequest) async -> PendantStorageCheck {
        guard let pageIngestor else { return PendantStorageCheck(skippedReason: "vault unavailable") }
        let stop = pageIngestor.freeingStop
        let check = await FreeingRun(link: BluetoothLink(client: self, source: source), vault: pageIngestor, stop: stop, coverage: coverage,
                                     pages: read.pages, tracker: { self.read.tracker }, request: request).run()
        if check.sawWrongResult { onWrongFreeing?() }
        if check.outcome == .exact { syncPagesFreed += check.requestedCount }
        if check.requestedThrough != nil { read.forbidFreeing("the Pendant was asked to free its pages already") }
        if stop.isSet {
            freeingBlock = .stopped
        } else {
            freeingBlock = check.stop.flatMap { $0.isUnreadable == true ? .unreadablePage(index: $0.index) : nil }
        }
        return check
    }

    private struct BluetoothLink: FreeingLink {
        let client: PendantClient
        let source: CBCharacteristic
        var isOpen: Bool { client.state == .ready && client.dataCharacteristic === source && !Task.isCancelled }
        var isWritten: Bool { !client.writeInFlight && client.outboundQueue.isEmpty }
        var status: (time: Double, status: PendantDeviceStatus)? {
            guard let sample = client.storageSample, let status = client.deviceStatus else { return nil }
            return (sample.time, status)
        }
        func askStatus() -> Bool { isOpen && client.send(.getDeviceStatus) }
        func sendDelete(through index: UInt32) -> Bool { isOpen && client.send(.deleteFlashPages(olderThanOrEqualToIndex: index)) }
    }

    @discardableResult
    private func send(_ command: PendantCommand) -> Bool {
        guard state == .ready,
              let peripheral = connectedPeripheral,
              controlCharacteristic != nil else {
            lastEvent = "Pendant is not ready"
            return false
        }
        let index = nextMessageIndex()
        let payload = PendantWire.encodeApplicationCommand(command, requestID: index &+ 1)
        do {
            let fragments = try PendantWire.encodeFragments(
                payload: payload,
                messageIndex: index,
                maximumWriteLength: peripheral.maximumWriteValueLength(for: .withResponse)
            )
            outboundQueue.append(contentsOf: fragments)
            writeNextFragmentIfPossible()
            lastEvent = "Queued \(String(describing: command))"
            return true
        } catch {
            lastEvent = "Could not encode command: \(error.localizedDescription)"
            return false
        }
    }

    private func nextMessageIndex() -> UInt32 {
        let current = messageIndex
        messageIndex &+= 1
        return current
    }

    /// Bluetooth turned on (or on again). Connect as before, unless the user or a pairing failure stopped it.
    private func resumeAfterBluetoothOn() {
        guard !reconnectPolicy.isStopped else { return }
        if hasRememberedPendant || !connectionPlan.mayScan { connectAutomatically() } else { scan() }
    }

    private func becomeReadyIfPossible() {
        guard state != .ready,
              controlCharacteristic != nil,
              dataCharacteristic != nil,
              dataNotificationsReady,
              bootstrapWriteSucceeded else { return }
        state = .ready
        readyTimeLimitTask?.cancel()
        readyTimeLimitTask = nil
        lastEvent = "Pendant is ready"
        defaults.set(connectedPeripheral?.identifier.uuidString, forKey: Self.rememberedPeripheralKey)
        _ = reconnectPolicy.handle(.ready)
        connectionPlan.becameReady()
        readySince = .now
        // Only a link that stays ready for a while makes the next loss a fresh one, with the first retry delay.
        stableReadyTask?.cancel()
        stableReadyTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: ReconnectPolicy.stableReadyTime)
            guard !Task.isCancelled, let self, self.state == .ready else { return }
            _ = self.reconnectPolicy.handle(.readyStable)
        }
        restartIdleDetection()
        requestDeviceInfo()
        requestDeviceStatus()
    }

    /// The encrypted control write prompts macOS to bond on first use.
    private func triggerPairingIfPossible() {
        guard !bootstrapSent,
              let peripheral = connectedPeripheral,
              controlCharacteristic != nil else { return }
        bootstrapSent = true
        let index = nextMessageIndex()
        let command = PendantWire.encodeApplicationCommand(
            .setCurrentTime(millisecondsSince1970: Int64(Date().timeIntervalSince1970 * 1_000)),
            requestID: index &+ 1
        )
        do {
            let fragments = try PendantWire.encodeFragments(
                payload: command,
                messageIndex: index,
                maximumWriteLength: peripheral.maximumWriteValueLength(for: .withResponse)
            )
            outboundQueue.append(contentsOf: fragments)
            writeNextFragmentIfPossible()
            lastEvent = "Waiting for pendant pairing"
        } catch {
            failConnection("Could not prepare the pairing command")
        }
    }

    /// `.withResponse` permits only one logical write at a time. Advance the
    /// queue from `didWriteValueFor` so a failed fragment stops the command.
    private func writeNextFragmentIfPossible() {
        guard !writeInFlight,
              !outboundQueue.isEmpty,
              let peripheral = connectedPeripheral,
              let characteristic = controlCharacteristic else { return }
        writeInFlight = true
        peripheral.writeValue(outboundQueue.removeFirst(), for: characteristic, type: .withResponse)
    }

    private func clearConnection() {
        connection.end()
        readyTimeLimitTask?.cancel()
        readyTimeLimitTask = nil
        stableReadyTask?.cancel()
        stableReadyTask = nil
        isWaitingForPendant = false
        request = nil
        linkOpenSince = nil
        linkIsRestored = false
        readySince = nil
        deviceStatus = nil
        storageSample = nil
        livePages.reset()
        lastCleanup = nil
        controlCharacteristic = nil
        dataCharacteristic = nil
        batteryCharacteristic = nil
        dataNotificationsReady = false
        bootstrapSent = false
        bootstrapWriteSucceeded = false
        outboundQueue = []
        writeInFlight = false
        connectedName = nil
        batteryPercent = nil
        lastPayloadByteCount = nil
        idleDetectionTask?.cancel()
        idleDetectionTask = nil
        isSyncIdle = false
        fragments.withLock { $0 = (nil, FragmentBuffer()) }
    }

    /// Call when a request ends without a link, before `clearConnection`.
    private func noteRequestEnd(_ end: ConnectionPlan.RequestEnd) {
        guard let request else { return }
        connectionPlan.requestEnded(end, delay: request.delay, after: .now - request.made)
    }

    /// Call when a link ends, before `clearConnection`.
    private func noteStableLink() {
        if connectionPlan.wasStable(readyFor: readySince.map { .now - $0 }) { _ = reconnectPolicy.handle(.readyStable) }
    }

    private static let pairingResetMessage = "The pendant and this Mac no longer agree about their pairing. Remove the pendant under System Settings > Bluetooth, then connect again."

    /// Ends the attempt. `pairing` is true for a failure of the pairing step itself: it never retries.
    /// `error` is sorted by `ReconnectPolicy.classifyPairingError`.
    private func failConnection(_ message: String, error: Error? = nil, pairing: Bool = false) {
        if let connectedPeripheral { central?.cancelPeripheralConnection(connectedPeripheral) }
        noteStableLink()
        clearConnection()
        state = enabled ? .disconnected : .disabled
        lastEvent = message
        guard enabled else { return }
        send(pairing ? .pairingFailed : Self.event(for: error, otherwise: .connectFailed))
    }

    private static func event(for error: Error?, otherwise: ReconnectPolicy.Event) -> ReconnectPolicy.Event {
        switch ReconnectPolicy.classifyPairingError(error) {
        case .broken: .pairingFailed
        case .suspect: .pairingSuspect
        case .none: otherwise
        }
    }

    /// Gives the policy an event that ended an attempt. If the policy stopped because of the pairing,
    /// the screen shows the repair callout.
    private func send(_ event: ReconnectPolicy.Event) {
        let manual = reconnectPolicy.tryingOnce
        let action = reconnectPolicy.handle(event)
        if reconnectPolicy.stoppedBecauseOfPairing {
            needsPairingReset = true
            lastEvent = manual ? "The reconnect attempt failed. Check Bluetooth and pair the Pendant again." : Self.pairingResetMessage
        }
        apply(action)
    }

    private func startReadyTimeLimit(for peripheral: CBPeripheral) {
        readyTimeLimitTask?.cancel()
        let limit = connectionPlan.readyLimit
        readyTimeLimitTask = Task { @MainActor [weak self] in
            for _ in 0..<limit.steps {
                try? await Task.sleep(for: limit.each)
                guard !Task.isCancelled else { return }
            }
            guard !Task.isCancelled, let self, self.isCurrent(peripheral), self.state != .ready else { return }
            self.failConnection("The pendant did not become ready in time")
        }
    }

    /// CoreBluetooth invalidates every connection and request when it turns off or resets, and may send no
    /// disconnect callback. Forget them here. The old peripheral objects are not valid any more.
    private func bluetoothBecameUnusable() {
        cancelRetry()
        clearConnection()
        discovered = [:]
        if let central, !ConnectionPlan.keepsRestored(in: central.state) { restoredPeripherals = [] }
    }

    /// The client is disabled. What iOS gave back must not stay connected, but nothing may be sent before Bluetooth is on:
    /// until then the list is kept, and the next change of Bluetooth comes here again.
    private func letGoOfRestored(_ central: CBCentralManager) {
        if central.state == .poweredOn { restoredPeripherals.forEach(central.cancelPeripheralConnection) }
        if !ConnectionPlan.keepsRestored(in: central.state) { restoredPeripherals = [] }
    }

    private func bluetoothStateChanged(_ central: CBCentralManager) {
        bluetoothIsOn = central.state == .poweredOn
        switch central.state {
        case .poweredOn:
            // A fast off-and-on can be seen as poweredOn twice: drop any old connection first.
            let restored = restoredPeripherals
            bluetoothBecameUnusable()
            state = .disconnected
            lastEvent = "Bluetooth is available"
            continueRestored(restored)
            resumeAfterBluetoothOn()
        case .unauthorized:
            bluetoothBecameUnusable()
            state = .unauthorized
            lastEvent = "Bluetooth permission is required"
        case .unsupported, .poweredOff:
            bluetoothBecameUnusable()
            state = .bluetoothUnavailable
            lastEvent = "Bluetooth is unavailable"
        case .resetting, .unknown:
            bluetoothBecameUnusable()
            state = .bluetoothUnavailable
            lastEvent = "Bluetooth is not ready"
        @unknown default:
            bluetoothBecameUnusable()
            state = .bluetoothUnavailable
            lastEvent = "Unknown Bluetooth state"
        }
    }

    private func isCurrent(_ peripheral: CBPeripheral) -> Bool {
        enabled && connectedPeripheral === peripheral
    }
}

extension PendantClient: CBCentralManagerDelegate {
    nonisolated public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        Task { @MainActor in
            guard self.central === central else { return }
            guard self.enabled else { return self.letGoOfRestored(central) }
            self.bluetoothStateChanged(central)
        }
    }

    #if os(iOS)
    /// Comes before the first state update, when iOS starts the app again.
    nonisolated public func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        let peripherals = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
        Task { @MainActor in
            guard self.central === central else { return }
            self.restoredPeripherals = peripherals
        }
    }
    #endif

    nonisolated public func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let identifier = peripheral.identifier
        let name = peripheral.name
            ?? advertisementData[CBAdvertisementDataLocalNameKey] as? String
            ?? "Pendant"
        let strength = RSSI.intValue
        Task { @MainActor in
            guard self.central === central, self.enabled, self.state == .scanning else { return }
            self.discovered[identifier] = peripheral
            let candidate = PendantCandidate(id: identifier, name: name, rssi: strength)
            self.candidates.removeAll { $0.id == identifier }
            self.candidates.append(candidate)
            self.candidates.sort { $0.rssi > $1.rssi }
            self.lastEvent = "Found \(self.candidates.count) pendant\(self.candidates.count == 1 ? "" : "s")"
            // During any scan the remembered pendant is connected to when it appears, unless stopped.
            if identifier == self.rememberedIdentifier, !self.reconnectPolicy.isStopped {
                self.connectAutomatically()
            }
        }
    }

    nonisolated public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        Task { @MainActor in
            guard self.central === central, self.isCurrent(peripheral) else { return }
            // A restored link may have opened just before it was looked at: its services are being found already.
            if self.linkIsRestored { return }
            self.linkOpened(peripheral)
        }
    }

    nonisolated public func centralManager(
        _ central: CBCentralManager,
        didFailToConnect peripheral: CBPeripheral,
        error: Error?
    ) {
        Task { @MainActor in
            guard self.central === central, self.connectedPeripheral === peripheral else { return }
            self.noteRequestEnd(.failed(error))
            self.failConnection(
                error.map { "Connection failed: \($0.localizedDescription)" } ?? "Connection failed",
                error: error
            )
        }
    }

    nonisolated public func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        error: Error?
    ) {
        Task { @MainActor in
            guard self.central === central, self.connectedPeripheral === peripheral else { return }
            let kind = ReconnectPolicy.classifyDisconnect(
                waitingForConnect: self.isWaitingForPendant,
                peripheralIsConnecting: peripheral.state == .connecting
            )
            // A late callback for an old attempt must not tear down the new one.
            if kind == .ignore { return }
            self.noteRequestEnd(.disconnected)
            self.noteStableLink()
            self.clearConnection()
            self.state = self.enabled ? .disconnected : .disabled
            self.lastEvent = self.enabled
                ? (error.map { "Disconnected: \($0.localizedDescription)" } ?? "Disconnected")
                : "Bluetooth is disabled"
            guard self.enabled else { return }
            self.send(Self.event(for: error, otherwise: kind == .linkLost ? .linkLost : .connectFailed))
        }
    }
}

extension PendantClient: CBPeripheralDelegate {
    nonisolated public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        let services = peripheral.services ?? []
        let hasAudioService = services.contains { $0.uuid.uuidString.uppercased() == PendantUUIDs.audioService }
        Task { @MainActor in
            guard self.isCurrent(peripheral) else { return }
            if let error {
                self.failConnection("Service discovery failed: \(error.localizedDescription)", error: error)
                return
            }
            guard hasAudioService else {
                self.failConnection("This device does not offer the pendant audio service")
                return
            }
            for service in services {
                peripheral.discoverCharacteristics(nil, for: service)
            }
        }
    }

    nonisolated public func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: Error?
    ) {
        let characteristics = service.characteristics ?? []
        let serviceUUID = service.uuid.uuidString.uppercased()
        Task { @MainActor in
            guard self.isCurrent(peripheral) else { return }
            if let error {
                self.failConnection("Characteristic discovery failed: \(error.localizedDescription)", error: error)
                return
            }
            for characteristic in characteristics {
                switch characteristic.uuid.uuidString.uppercased() {
                case PendantUUIDs.control:
                    self.controlCharacteristic = characteristic
                case PendantUUIDs.data:
                    self.dataCharacteristic = characteristic
                    let source = ObjectIdentifier(characteristic)
                    self.fragments.withLock { $0 = (source, FragmentBuffer()) }
                    peripheral.setNotifyValue(true, for: characteristic)
                    // Notifications that are on already may give no callback.
                    if self.linkIsRestored, characteristic.isNotifying { self.dataNotificationsReady = true }
                case PendantUUIDs.batteryLevel:
                    self.batteryCharacteristic = characteristic
                    peripheral.readValue(for: characteristic)
                    peripheral.setNotifyValue(true, for: characteristic)
                default:
                    break
                }
            }
            if serviceUUID == PendantUUIDs.audioService {
                guard self.controlCharacteristic != nil, self.dataCharacteristic != nil else {
                    self.failConnection("This device does not expose the required pendant characteristics")
                    return
                }
                self.triggerPairingIfPossible()
                self.becomeReadyIfPossible()
            }
        }
    }

    nonisolated public func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateNotificationStateFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        let uuid = characteristic.uuid.uuidString.uppercased()
        let notifying = characteristic.isNotifying
        Task { @MainActor in
            guard self.isCurrent(peripheral), uuid == PendantUUIDs.data else { return }
            if let error {
                self.dataNotificationsReady = false
                self.failConnection("Could not enable pendant notifications: \(error.localizedDescription)", error: error)
                return
            }
            self.dataNotificationsReady = notifying
            self.becomeReadyIfPossible()
        }
    }
    nonisolated public func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        let value = characteristic.value
        let uuid = characteristic.uuid.uuidString.uppercased()
        guard error == nil, let value, uuid == PendantUUIDs.data else {
            Task { @MainActor in
                guard self.isCurrent(peripheral) else { return }
                if let error {
                    self.lastEvent = "Pendant update failed: \(error.localizedDescription)"
                } else if uuid == PendantUUIDs.batteryLevel, let level = value?.first {
                    self.batteryPercent = min(100, Int(level))
                }
            }
            return
        }
        let received = ProcessInfo.processInfo.systemUptime
        let payload: Data
        do {
            let fragment = try PendantWire.decodeEnvelope(value)
            let source = ObjectIdentifier(characteristic)
            guard let complete = try fragments.withLock({ state -> Data? in
                guard state.source == source else { return nil }
                return try state.buffer.receive(fragment)
            }) else { return }
            payload = complete
        } catch {
            Task { @MainActor in
                guard self.isCurrent(peripheral) else { return }
                self.lastEvent = "Ignored malformed pendant data"
                // It may have been part of any page, so nothing may be freed after this sync. It is not a failure for
                // the person to see: if a page was lost, it shows as missing.
                guard self.syncing else { return }
                self.read.unreadableData()
                // A plan that is being verified now must not be used.
                self.livePages.reset()
            }
            return
        }
        unhandledMessages.withLock { $0 += 1 }
        Task { @MainActor in
            defer { self.unhandledMessages.withLock { $0 -= 1 } }
            guard self.isCurrent(peripheral), self.dataCharacteristic === characteristic else { return }
            if let status = PendantDeviceStatusParser.decode(from: payload) {
                self.lastStatusAnswer = .now
                if self.deviceStatus != status { self.deviceStatus = status }
                if let used = status.usedPages, let total = status.totalPages {
                    self.storageSample = (received, total, used)
                    if self.report != nil, received >= self.syncStarted {
                        if self.read.gate.targetPages == nil, self.report?.outstandingPage == nil {
                            self.report?.oldestFlashPage = status.oldestFlashPage
                            self.report?.newestFlashPage = status.newestFlashPage
                        }
                        self.read.noteStatus(usedPages: used, range: status.heldPages,
                                             at: ProcessInfo.processInfo.systemUptime - self.syncStarted)
                    }
                }
            }
            do {
                if let ingestor = await self.vaultOpener.current(),
                   let ingestion = try await ingestor.ingest(payload, deviceID: peripheral.identifier.uuidString) {
                    guard self.isCurrent(peripheral), self.dataCharacteristic === characteristic else { return }
                    // A page was saved, so the vault works. Pages that arrive between syncs count too.
                    self.pageVaultError = PageStoreFailure.messageAfterSavedPage(self.pageVaultError)
                    // Only a page counts as the pendant still sending; status messages arrive all the time.
                    self.restartIdleDetection()
                    if case .stored = ingestion.result { self.storedPageCount += 1 }
                    self.onStoredPage?(ingestion)
                    if self.report == nil || self.report?.outstandingPage != nil {
                        if let summary = ingestion.summary, !summary.hasEncryptedAudio, !ingestion.isReleasedClash {
                            switch ingestion.result {
                            case .stored(let record), .duplicate(let record): self.livePages.append(record)
                            }
                        } else {
                            self.livePages.reset()
                        }
                    }
                    guard self.report != nil, received >= self.syncStarted else {
                        self.publishProgress(payload.count, "Stored pendant page locally")
                        self.onPayload?(payload)
                        return
                    }
                    let stored = ProcessInfo.processInfo.systemUptime
                    self.transfer.record(received: received, stored: stored)
                    self.report?.note(index: ingestion.storageBuffer.pageIndex ?? 0, elapsed: received - self.syncStarted, ingestDelay: stored - received)
                    // The time is the time it was handled, so pages that wait for the disk do not look late.
                    self.read.stored(ingestion, at: stored - self.syncStarted)
                    if ingestion.summary?.hasEncryptedAudio == true { self.encryptedPagesInLastSync += 1 }
                    if ingestion.summary == nil { self.unreadPagesInSync += 1 }
                    self.syncPagesReceived += 1
                    if case .stored = ingestion.result { self.syncPagesNew += 1 }
                    self.publishProgress(payload.count, ingestion.summary == nil
                        ? "Stored raw page; metadata needs review"
                        : "Stored pendant page locally")
                } else {
                    self.publishProgress(payload.count, "Received pendant data")
                }
            } catch PendantPageIngestorError.deviceReportedPageError {
                guard self.isCurrent(peripheral), self.dataCharacteristic === characteristic else { return }
                self.livePages.reset()
                // The pendant itself says it cannot read this page and sent none of its data, so there is
                // nothing to store. It is not a failure of ours (the ingestor logs it). A later read may still bring it, so
                // freeing stops before it (`firstBadPage`), unless an earlier read stored it.
                self.restartIdleDetection()
                // An absent index means 0. Its place among the other pages is noted before the look for a copy, which takes time.
                let flagged = (try? PendantStorageBufferParser.decode(from: payload)).flatMap { Int(exactly: $0.pageIndex ?? 0) }
                let isOfRead = self.report != nil && received >= self.syncStarted
                let arrival = isOfRead ? flagged.map { self.read.flaggedArrives($0, at: ProcessInfo.processInfo.systemUptime - self.syncStarted) } : nil
                let copy = await self.vaultOpener.current()?.storedCopy(ofFlagged: payload, deviceID: peripheral.identifier.uuidString)
                guard self.isCurrent(peripheral), self.dataCharacteristic === characteristic else { return }
                if self.report != nil, received >= self.syncStarted {
                    self.syncPagesFlagged += 1
                    if let flagged, let arrival {
                        self.report?.note(index: UInt64(flagged), elapsed: received - self.syncStarted, ingestDelay: nil)
                        self.read.flagged(flagged, copy: copy, arrival: arrival, at: ProcessInfo.processInfo.systemUptime - self.syncStarted)
                    }
                }
                self.publishProgress(payload.count, "Skipped a page the pendant could not read")
            } catch {
                guard self.isCurrent(peripheral), self.dataCharacteristic === characteristic else { return }
                self.livePages.reset()
                // Several unrelated failures land here (a page the pendant flagged as bad,
                // a missing field, a disk error); say which, and how many, instead of
                // blaming local storage for all of them.
                self.restartIdleDetection()
                self.pageStoreFailureCount += 1
                // The failed page's index decides whether earlier pages may still be freed. An absent index means 0
                // (protobuf3), and a payload that cannot be decoded has an unknown index.
                let failedPage = try? PendantStorageBufferParser.decode(from: payload)
                let failure = PageStoreFailure(error, index: failedPage.map { $0.pageIndex ?? 0 })
                if self.report != nil, received >= self.syncStarted {
                    self.report?.failures += 1
                    self.read.failed(failure, at: ProcessInfo.processInfo.systemUptime - self.syncStarted)
                } else {
                    self.read.failedOutside(failure)
                }
                self.pageVaultError = failure.message(count: self.pageStoreFailureCount)
                self.lastEvent = self.pageVaultError ?? "Local page vault error"
            }
            self.onPayload?(payload)
        }
    }

    private func publishProgress(_ bytes: Int, _ message: String) {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastProgress >= 0.25 else { return }
        lastProgress = now
        lastPayloadByteCount = bytes
        lastEvent = message
    }

    nonisolated public func peripheral(
        _ peripheral: CBPeripheral,
        didWriteValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        Task { @MainActor in
            guard self.isCurrent(peripheral), characteristic === self.controlCharacteristic else { return }
            self.writeInFlight = false
            if let error {
                self.outboundQueue = []
                // macOS returns insufficientEncryption or insufficientAuthentication
                // on the first bootstrap writes while it silently negotiates bonding;
                // retry until bonding lands instead of treating the OS's own pairing
                // handshake as a failure.
                let bondingHandshakeCodes: Set<CBATTError.Code> = [.insufficientEncryption, .insufficientAuthentication]
                if self.bootstrapSent, !self.bootstrapWriteSucceeded,
                   let attCode = (error as? CBATTError)?.code, bondingHandshakeCodes.contains(attCode),
                   self.bootstrapEncryptionRetryCount < Self.maximumBootstrapEncryptionRetries {
                    self.bootstrapEncryptionRetryCount += 1
                    self.bootstrapSent = false
                    _ = self.reconnectPolicy.handle(.encryptionErrorSeen)
                    self.lastEvent = "Waiting for pendant pairing to complete"
                    Task { @MainActor in
                        try? await Task.sleep(for: Self.bootstrapRetryDelay)
                        // No-op if the connection moved on (disconnected, replaced) meanwhile.
                        guard self.isCurrent(peripheral) else { return }
                        self.triggerPairingIfPossible()
                    }
                    return
                }
                if let attCode = (error as? CBATTError)?.code, bondingHandshakeCodes.contains(attCode) {
                    self.failConnection("Pairing did not complete (\(error.localizedDescription)). Remove the pendant under System Settings > Bluetooth, then connect again and accept the pairing prompt.", pairing: true)
                    return
                }
                self.failConnection("Pendant write failed: \(error.localizedDescription)", error: error)
                return
            }
            if self.bootstrapSent, !self.bootstrapWriteSucceeded {
                self.bootstrapWriteSucceeded = true
                self.becomeReadyIfPossible()
            }
            self.writeNextFragmentIfPossible()
        }
    }
}

#if os(iOS)
/// Keeps the app running during a short pause in which no connection request is open. If iOS does not give the time, or
/// takes it back, `expired` makes the request before the app is suspended.
private final class PauseHold: Sendable {
    private let done = DispatchSemaphore(value: 0)

    init(atMost seconds: TimeInterval, expired: @escaping @MainActor @Sendable () -> Void) {
        let done = done
        // The app runs for as long as the block runs. iOS calls the block a second time when the time is over.
        ProcessInfo.processInfo.performExpiringActivity(withReason: "Connect to the Pendant") { isExpired in
            if isExpired {
                // Apple does not say on which thread this call comes, and `sync` on the main thread itself would crash.
                if Thread.isMainThread {
                    MainActor.assumeIsolated { expired() }
                } else {
                    DispatchQueue.main.sync { MainActor.assumeIsolated { expired() } }
                }
                done.signal()
            } else {
                _ = done.wait(timeout: .now() + seconds)
            }
        }
    }

    func end() { done.signal() }
}
#endif
