import Foundation
import PendantKit
import UIKit

/// Puts the parts together: what to do at each start, and what to do when something changed.
@MainActor
final class AppModel: ObservableObject {
    static let addressKey = "PhoneTest.receiverAddress"
    static let differsKey = "PhoneTest.idDiffers"
    static let deviceLineEvery: TimeInterval = 1_800

    let journal = Journal()
    private(set) lazy var uploader = Uploader(journal: journal)
    lazy var picker = AccessoryPicker(journal: journal)
    private lazy var notifier = Notifier()
    private(set) var collector: Collector?
    var ledger: PendantPageLedger?

    @Published private(set) var step = WakePlan.Step.waitForFirstUnlock
    /// A problem of the app itself, in plain words.
    @Published var problem: String?
    @Published var askingTheMac = false

    private var isPrepared = false
    private var isWaitingForUnlock = false
    private var group = PageGroup()
    private var ledgerChange: Int?
    private var willLook = false
    private var clock = AwakeClock(.now)
    private var lastDeviceLine = Date.distantPast
    private var wentAway: Date?
    private var wasOpened = false
    private var watching: [any NSObjectProtocol] = []

    // MARK: Starts

    /// At the launch, the state of the app is always "background", so the line "opened by the person" tells who started it.
    func launched(forBluetooth: Bool) {
        journal.note("start reason=\(forBluetooth ? "bluetooth" : "other")")
        watchTheSystem()
        prepare()
        Task { await look() }
        Task {
            try? await Task.sleep(for: .seconds(4))
            if !wasOpened { journal.note("iOS started the app: the person did not open it") }
        }
    }

    func systemHasUploadEvents(_ done: @escaping () -> Void) {
        journal.note("iOS has upload events for the app")
        prepare()
        // Before the first unlock there is no session that could take the events.
        guard isPrepared else { return done() }
        uploader.systemWaits = done
    }

    func opened() {
        let away = wentAway.map { " background-seconds=\(Int(-$0.timeIntervalSinceNow))" } ?? ""
        wentAway = nil
        wasOpened = true
        journal.note("opened by the person\(away)")
        prepare()
        guard isPrepared else { return }
        if uploader.receiver == nil { loadReceiver() }
        collector?.wake()
        noteDevice()
        if uploader.receiver != nil { Task { await askTheMac() } }
        refresh()
    }

    func wentToBackground() {
        guard wasOpened else { return } // a start in the background
        wentAway = .now
        journal.note("in the background")
        refresh()
        uploader.sendLog(now: true)
    }

    /// Opens what is on the disk and starts. Does nothing when that was done before.
    private func prepare() {
        guard !isPrepared else { return }
        guard FirstUnlock.isOver(mark: Storage.unlockMark) else { return waitForUnlock() }
        do {
            try Storage.prepare()
            journal.open(folder: Storage.notes)
            let ledger = try PendantPageLedger.shared(rootURL: Storage.vault)
            let queue = try UploadQueue(file: Storage.confirmedPages)
            isPrepared = true
            problem = nil
            self.ledger = ledger
            loadReceiver()
            uploader.changed = { [weak self] in self?.objectWillChange.send() }
            uploader.isAllowed = !UserDefaults.standard.bool(forKey: Self.differsKey)
            ledgerChange = ledger.changeCount
            uploader.start(ledger: ledger, queue: queue)
            let newest = ledger.records.max { ($0.receivedAt, $0.identity.pageIndex) < ($1.receivedAt, $1.identity.pageIndex) }
            journal.note("pages stored=\(ledger.recordCount) waiting=\(uploader.waiting)"
                + (newest.map { " newest=\($0.identity.pageIndex) stored-seconds-ago=\(Int(-$0.receivedAt.timeIntervalSinceNow))" } ?? ""))
        } catch {
            problem = "The app cannot open its files (\(ErrorKind.name(error)))."
            journal.note("the files could not be opened: \(ErrorKind.name(error))")
            return
        }
        collect()
        noteDevice()
        refresh()
    }

    private func waitForUnlock() {
        step = .waitForFirstUnlock
        guard !isWaitingForUnlock else { return }
        isWaitingForUnlock = true
        journal.note("the iPhone was not unlocked yet: waiting")
    }

    /// Decides the step, and starts the Bluetooth client when the Pendant ID is saved.
    func collect() {
        guard isPrepared else { return }
        let store = PendantIDStore(folder: Storage.library)
        let saved: String?
        do {
            saved = try store.saved()
        } catch {
            problem = "The saved Pendant ID cannot be read. Nothing is collected."
            journal.note("the saved Pendant ID could not be read")
            return
        }
        journal.hide(saved)
        let differs = UserDefaults.standard.bool(forKey: Self.differsKey)
        if saved != nil, !differs, collector == nil { makeCollector() }
        step = WakePlan.step(unlocked: true, hasSavedID: saved != nil, idDiffers: differs,
                             remembersPendant: collector?.client.hasRememberedPendant ?? false)
        journal.note("step=\(step)")
        switch step {
        case .collect:
            collector?.client.enableIfRemembered()
            picker.start()
        case .addPendant:
            picker.start()
        case .stopIDDiffers:
            stopCollecting()
        case .waitForFirstUnlock, .getTheID:
            break
        }
    }

    private func makeCollector() {
        let collector = Collector(journal: journal)
        self.collector = collector
        collector.changed = { [weak self] in self?.refresh() }
        collector.pagesMayHaveArrived = { [weak self] in self?.lookForPagesSoon() }
        picker.added = { [weak self] in self?.adopt($0) }
        picker.ready = { [weak self] known in
            // The accessory was added, but the app ended before it could remember it.
            if let self, let id = known.first, self.collector?.client.hasRememberedPendant == false { self.adopt(id) }
        }
        picker.failed = { [weak self] in self?.problem = "The Pendant was not added (\($0)). Hold it near the iPhone and try again." }
        picker.removed = { [weak self] in self?.refresh() }
    }

    private func adopt(_ id: UUID) {
        guard step == .addPendant || step == .collect else { return }
        journal.note("the Pendant was added")
        collector?.client.adopt(id)
        collect()
        refresh()
    }

    /// The IDs differ: no more pages may be stored under this ID.
    private func stopCollecting() {
        uploader.isAllowed = false
        uploader.cancelAll()
        collector?.client.disable() // and keep it: iOS allows one Bluetooth manager for each restore identifier
    }

    // MARK: What the app looks at

    private func watchTheSystem() {
        let center = NotificationCenter.default
        func watch(_ name: Notification.Name, _ action: @escaping @MainActor (AppModel) -> Void) {
            watching.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { if let self { action(self) } }
            })
        }
        watch(UIApplication.protectedDataDidBecomeAvailableNotification) { model in
            if !model.isPrepared { model.journal.note("the iPhone was unlocked") }
            model.prepare()
        }
        watch(.NSProcessInfoPowerStateDidChange) { $0.noteDevice() }
        watch(UIDevice.batteryStateDidChangeNotification) { $0.noteDevice() }
        watch(UIApplication.backgroundRefreshStatusDidChangeNotification) { $0.noteDevice() }
    }

    func noteDevice() {
        lastDeviceLine = .now
        journal.note(DeviceFacts.line())
    }

    /// Runs only while iOS lets the app run. A long gap between two looks is written in the log.
    private func look() async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(AwakeClock.step))
            let now = Date.now
            if let gap = clock.seen(now) {
                journal.note("awake again after seconds=\(gap)")
                collector?.wake()
            }
            prepare()
            guard isPrepared else { continue }
            if now.timeIntervalSince(lastDeviceLine) >= Self.deviceLineEvery { noteDevice() }
            lookForPages()
            collector?.syncIfNeeded()
            if group.isQuiet(at: now), let line = group.finish() { journal.note(line) }
            if uploader.receiver == nil { loadReceiver() }
            uploader.send()
            uploader.sendLog()
            uploader.noteSilence()
            refresh()
        }
    }

    /// One look for all the packets of a second. A look goes through the list of all pages.
    private func lookForPagesSoon() {
        guard !willLook else { return }
        willLook = true
        Task {
            try? await Task.sleep(for: .seconds(1))
            willLook = false
            lookForPages()
        }
    }

    /// Asks the ledger only when something was stored since the last look.
    func lookForPages() {
        guard let ledger, ledger.changeCount != ledgerChange else { return }
        ledgerChange = ledger.changeCount
        let new = uploader.add(ledger.records)
        guard !new.isEmpty else { return }
        if let line = group.add(new.map(\.identity.pageIndex), at: .now) { journal.note(line) }
        uploader.send()
    }

    /// The screen, and the notifications for problems that only the person can solve.
    func refresh() {
        objectWillChange.send()
        guard isPrepared else { return }
        let change = notifier.update(problems)
        for notice in change.give.sorted(by: { $0.rawValue < $1.rawValue }) { journal.note("notice given=\(notice.rawValue)") }
        for notice in change.take.sorted(by: { $0.rawValue < $1.rawValue }) { journal.note("notice over=\(notice.rawValue)") }
    }

    var problems: Set<Notice> {
        var found: Set<Notice> = []
        if step == .stopIDDiffers { found.insert(.idDiffers) }
        if uploader.wrongKey { found.insert(.wrongKey) }
        if let collector, step == .collect {
            if collector.client.needsPairingReset { found.insert(.pairing) }
            // While Bluetooth is off, the system knows no accessory.
            if collector.client.needsAddingAgain, collector.bluetoothIsOn { found.insert(.addAgain) }
        }
        return found
    }

    var storedPages: Int { ledger?.recordCount ?? 0 }
    var lastPage: Date? { uploader.newestPage }
}
