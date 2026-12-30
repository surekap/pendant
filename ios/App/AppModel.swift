import ChinwaggleUI
import Combine
import Domain
import Foundation
import PendantKit
import UIKit

/// Puts the parts together: what to do at each start, and what to do when something changed.
@MainActor
final class AppModel: ObservableObject {
    static let differsKey = "Phone.idDiffers"
    static let deviceLineEvery: TimeInterval = 1_800

    let journal = Journal()
    let library = LibraryStore()
    let player = Player()
    private(set) lazy var live = makeLive()
    private(set) lazy var glasses = makeGlasses()
    /// The recordings of the glasses, and the inbox of the Mac.
    private(set) lazy var sounds = makeSounds()
    /// Questions to ChatGPT or Claude.
    lazy var assistant = makeAssistant()
    private(set) lazy var chatGPT = makeChatGPT()
    private(set) lazy var assistantTools = AssistantTools(wire: assistantWire)
    let seen = SeenRecordings()
    let assistantWire: any AssistantWire = AssistantNetwork()
    /// One for all: each refresh ends the token before it.
    private(set) lazy var chatGPTTokens = ChatGPTConnection.tokens(.keychain, assistantWire)
    var assistantPlayer: AnyCancellable?
    /// The speech engine of all drafts.
    let engine: TurnEngine
    let quick: QuickTextMaker
    var languageCame: AnyCancellable?
    var liveWatching: Set<AnyCancellable> = []
    let files = FileImports()
    /// The checks and the drafts of the glasses recordings.
    let clips: ClipTexts
    /// Which pages the newest recording of the Mac needs, because the answer takes time.
    var newestQuick: (key: String, job: QuickJob?)?
    var isFindingQuick = false
    /// The last one that was played from the pages here.
    var playingLocal: LocalRecording?
    /// What the start of the app asked for. Nil when it was handled.
    var request: LaunchRequest?
    /// Nil before the first unlock: it reads the saved settings when it is made, and they look empty then.
    @Published private(set) var uploader: Uploader?
    /// While iCloud is the way to the Mac, or may become it.
    @Published var cloud: CloudPhone?
    @Published var ways = Ways() { didSet { if ways != oldValue { ways.save() } } }
    var lastAskedTailscale: Date?
    /// The tests give other ones.
    var makeClient: (PhoneLinkCode) -> MacClient = { MacClient($0) }
    var makeCloud: (_ only: String?, _ mark: String?, _ after: Task<Void, Never>?) -> CloudPhone? = { CloudPhone.real(folder: Storage.cloud, only: $0, mark: $1, after: $2) }
    /// One start or end at a time: two sync engines for one database break each other.
    var turningCloud: Task<Void, Never>?
    private let isUnlocked: () -> Bool
    private let makeUploader: (Journal) -> Uploader
    lazy var picker = AccessoryPicker(journal: journal)
    private lazy var notifier = Notifier()
    private(set) var collector: Collector?
    var ledger: PendantPageLedger?
    @Published var freeing = FreeingSettings()
    /// A test of the freeing that did not run yet.
    var freeTest: FreeingTestRequest? {
        get { (UserDefaults.standard.saved("Phone.freeTestRequest") as? Data).flatMap { try? JSONDecoder().decode(FreeingTestRequest.self, from: $0) } }
        set { UserDefaults.standard.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: "Phone.freeTestRequest") }
    }
    var lastFreeingLook: Date?
    /// Why it did not run yet, for the screen.
    @Published var freeTestWaits: String?
    @Published var freeTestResult: String?
    /// The last test that sent a command did exactly what was asked.
    var freeingTestPassed: Bool {
        get { UserDefaults.standard.saved("Phone.freeingTestPassed") as? Bool ?? false }
        set { UserDefaults.standard.set(newValue, forKey: "Phone.freeingTestPassed") }
    }
    /// The person asked for a test during a copy. It is kept only while the app runs.
    @Published private(set) var copyTestAsked: Date?
    @Published var copyTestWaits: String?
    @Published var copyTestRuns = false
    @Published var copyTestResult: String?
    func setCopyTest(_ asked: Date?) { (copyTestAsked, copyTestWaits) = (asked, nil) }
    /// The last test during a copy did exactly what was asked, and no checkpoint had a wrong result since.
    var checkpointTestPassed: Bool {
        get { UserDefaults.standard.saved("Phone.checkpointTestPassed") as? Bool ?? false }
        set { UserDefaults.standard.set(newValue, forKey: "Phone.checkpointTestPassed") }
    }
    /// The connection ended just after a command. The next read asks the Pendant for the result, so this is no problem yet.
    var checkpointWasCut = false
    var lastAsked: Date?
    /// The Mac collects from the Pendant itself.
    @Published var macCollects = false

    @Published private(set) var step = WakePlan.Step.waitForFirstUnlock
    /// A problem of the app itself, in plain words.
    @Published var problem: String?
    /// Why the Mac did not answer the last question, until it answers.
    @Published var macProblem: MacError?
    /// The files or the stored pages could not be opened. The app tries again at each wake.
    @Published var openingProblem: String?
    @Published var askingTheMac = false

    let launchedAt = Date.now
    /// Nothing that is saved may be read, and nothing written, while this is false.
    private(set) var isStarted = false
    /// Given by iOS when it has events for the uploads. Called when all of them were handled, or when there is no more time.
    private var systemWaits: [() -> Void] = []
    private var eventTime: ExtraTime?
    var isOpening = false
    private var mustReadIDAgain = false
    private var wasEnabled = false
    private var lastFailure: (text: String, date: Date)?
    private var isWaitingForUnlock = false
    var group = PageGroup()
    var ledgerChange: Int?
    var willLook = false
    var isLooking = false
    var lastLook: Date?
    var awake: ExtraTime?
    var lastEvent = Date.distantPast
    var lastWrite: Date?
    private var clock = AwakeClock(.now)
    private var lastDeviceLine = Date.distantPast
    private var freeSpace: Int64?
    var wentAway: Date?
    var wasOpened = false
    private var watching: [any NSObjectProtocol] = []
    private let network = NetworkWatch()

    /// The tests give other values.
    init(isUnlocked: @escaping () -> Bool = { FirstUnlock.isOver(mark: Storage.unlockMark) }, request: LaunchRequest = LaunchRequest(ProcessInfo.processInfo.arguments),
         makeUploader: @escaping (Journal) -> Uploader = { Uploader(journal: $0) }) {
        (self.isUnlocked, self.makeUploader) = (isUnlocked, makeUploader)
        engine = Self.makeQuickEngine()
        quick = QuickTextMaker(engine: engine)
        clips = ClipTexts(quick: quick, engine: engine)
        self.request = request.isEmpty ? nil : request
        files.note = { [journal] in journal.note($0) }
        files.link = { [weak self] in self?.uploader?.link }
        files.shown = { [library] in library.idsOfTheMac }
        library.note = { [journal] in journal.note($0) }
        quick.note = { [journal] in journal.note($0) }
        clips.note = { [journal] in journal.note($0) }
        library.deleted = { [weak self] in
            guard let self, let span = QuickRules.span($0) else { return }
            live.remove(span, of: LiveDevice.pendantID) // first: it gives its text to the drafts
            quick.remove(span)
        }
        seen.note = { [journal] in journal.note($0) }
        library.showed = { [weak self] in
            guard let self else { return }
            seen.look(at: recordingsForTheAssistant)
        }
        library.looked = { [weak self] in
            self?.followThePlayer()
            self?.lookForDraft()
        }
    }

    // MARK: Starts

    /// At the launch, the state of the app is always "background", so the line "opened by the person" tells who started it.
    func launched(forBluetooth: Bool) {
        journal.note("start reason=\(forBluetooth ? "bluetooth" : "other") phone-up-seconds=\(DeviceFacts.secondsSincePhoneStarted)")
        start()
        watchTheSystem()
        Task { await look() }
        Task {
            try? await Task.sleep(for: .seconds(4))
            if !wasOpened { journal.note("iOS started the app: the person did not open it") }
        }
    }

    func systemHasUploadEvents(_ done: @escaping () -> Void) {
        journal.note("iOS has upload events for the app")
        // The session that takes the events is made when the stored pages are open. Until then iOS keeps them.
        systemWaits.append(done)
        if eventTime == nil {
            eventTime = ExtraTime("Handle the upload events") { [weak self] in
                self?.journal.note("upload events: iOS ended the extra time")
                self?.tellTheSystem()
            }
        }
        start()
    }

    func tellTheSystem() {
        let waiting = systemWaits
        systemWaits = []
        waiting.forEach { $0() }
        eventTime?.end()
        eventTime = nil
    }

    func opened() {
        let away = wentAway.map { " background-seconds=\(Int(-$0.timeIntervalSinceNow))" } ?? ""
        wentAway = nil
        wasOpened = true
        journal.note("opened by the person\(away)")
        start()
        guard isStarted else { return }
        if uploader?.link == nil { loadLink() }
        collector?.wake()
        glasses.appOpened()
        files.appOpened()
        noteDevice()
        if uploader?.link != nil { Task { await askTheMac() } }
        live.activeChanged(true)
        quick.activeChanged(true)
        clips.activeChanged(true)
        assistant.activeChanged(true)
        looksForLocal() // in the background, nobody looked
        updateTimedNotices()
        askForNotifications()
        refresh()
    }

    /// Asks one time if the app may send notifications. Not while the welcome tour is open: the tour calls this when it closes.
    func askForNotifications() {
        guard !TourStore.holdsQuestions() else { return }
        notifier.askPermission { [weak self] isAllowed in
            self?.journal.note("notifications allowed=\(isAllowed)")
            self?.refresh()
            self?.updateTimedNotices()
        }
    }

    func wentToBackground() {
        guard wasOpened else { return } // a start in the background
        wentAway = .now
        live.activeChanged(false)
        quick.activeChanged(false)
        clips.activeChanged(false)
        assistant.activeChanged(false)
        writeNotes()
        journal.note("in the background")
        refresh()
        uploader?.sendLog(now: true)
        library.leave()
    }

    /// First what is quick: the saved ID and the Bluetooth client, because iOS gives a start in the background only a few
    /// seconds. Then the stored pages, which can be many. Called at each wake, and does only what is not done yet.
    func start() {
        if !isStarted {
            guard isUnlocked() else { return waitForUnlock() }
            do {
                try Storage.prepare()
            } catch {
                openingProblem = "The app cannot open its files (\(ErrorKind.name(error))). It tries again."
                return noteFailure("the files could not be opened: \(ErrorKind.name(error))")
            }
            // Forget what the system or a library read while the iPhone was locked.
            if isWaitingForUnlock { CFPreferencesAppSynchronize(kCFPreferencesCurrentApplication) }
            isStarted = true
            openingProblem = nil
            journal.open(folder: Storage.notes)
            let uploader = makeUploader(journal)
            uploader.changed = { [weak self] in self?.objectWillChange.send() }
            uploader.pagesConfirmed = { [weak self] in self?.library.macGotPages() }
            uploader.somethingCame = { [weak self] in self?.stayAwake() }
            uploader.eventsHandled = { [weak self] in self?.tellTheSystem() }
            self.uploader = uploader
            files.open(folder: Storage.imports)
            connect(uploader)
            uploader.isAllowed = !UserDefaults.standard.bool(forKey: Self.differsKey)
            collect()
            loadLink()
            loadFreeing()
            freeSpace = FreeDisk.bytes(at: Storage.library)
            seen.open(file: Storage.notes.appendingPathComponent("seen-recordings.json"))
            library.open(folder: Storage.notes)
            quick.open(folder: Storage.quickTexts)
            Task.detached(priority: .background) { AudioCache(folder: Storage.audio).clean() }
            LocalRecordings.clean(Storage.ownAudio)
            Task { await glasses.open() }
            assistant.start()
            takeRequest()
            noteDevice()
            refresh()
        } else if mustReadIDAgain {
            collect()
        }
        journal.open(folder: Storage.notes) // when that was not possible before
        openPages()
    }

    /// The same failure comes again at each try, so it gives a line only now and then.
    func noteFailure(_ text: String) {
        if let lastFailure, lastFailure.text == text, lastFailure.date.timeIntervalSinceNow > -300 { return }
        lastFailure = (text, .now)
        journal.note(text)
    }

    private func waitForUnlock() {
        step = .waitForFirstUnlock
        guard !isWaitingForUnlock else { return }
        isWaitingForUnlock = true
        journal.note("the iPhone was not unlocked yet: waiting")
    }

    /// Decides the step, and starts the Bluetooth client when the Pendant ID is saved.
    func collect() {
        guard isStarted else { return }
        if mustReadIDAgain { openingProblem = nil }
        mustReadIDAgain = false
        let store = PendantIDStore(folder: Storage.library)
        let saved: String?
        do {
            saved = try store.saved()
        } catch {
            mustReadIDAgain = true
            openingProblem = "The saved Pendant ID cannot be read. Nothing is collected. The app tries again."
            return noteFailure("the saved Pendant ID could not be read: \(ErrorKind.name(error))")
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
            if !wasEnabled { journal.note("bluetooth client ready after-ms=\(DeviceFacts.millisecondsSinceAppStarted)") }
            wasEnabled = true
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
        connectFreeing(to: collector)
        collector.client.onStoredPage = { [weak self] in self?.live.take($0) } // directly after the page was stored
        collector.changed = { [weak self] in self?.refresh() }
        collector.pagesMayHaveArrived = { [weak self] in
            self?.lookForPagesSoon()
            self?.stayAwake() // or iOS may suspend the app before the look
        }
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
        uploader?.isAllowed = false
        uploader?.cancelAll()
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
            if !model.isStarted { model.journal.note("the iPhone was unlocked") }
            model.start()
        }
        watch(.NSProcessInfoPowerStateDidChange) {
            $0.noteDevice()
            $0.clips.lookAgain()
        }
        watch(UIDevice.batteryStateDidChangeNotification) { $0.noteDevice() }
        watch(UIApplication.backgroundRefreshStatusDidChangeNotification) { $0.noteDevice() }
        network.start { [weak self] in self?.journal.note("network changed: \($0.text)") }
    }

    func noteDevice() {
        lastDeviceLine = .now
        journal.note("\(DeviceFacts.line()) \(network.facts?.text ?? "network=unknown")")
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
            start()
            guard isStarted else { continue }
            if now.timeIntervalSince(lastDeviceLine) >= Self.deviceLineEvery { noteDevice() }
            lookForPagesSoon()
            collector?.syncIfNeeded()
            if group.isDue(at: now), let line = group.finish(at: now) { journal.note(line) }
            uploader?.noteWhatIsDue()
            if uploader?.link == nil { loadLink() }
            askTheMacIfDue()
            keepTheWay()
            cloud?.lookIfDue(onScreen: UIApplication.shared.applicationState == .active)
            uploader?.send()
            uploader?.sendLog()
            uploader?.noteSilence()
            if UIApplication.shared.applicationState == .active { library.refreshIfDue(); lookForDraft() }
            await syncToFreeIfDue()
            await runFreeTestIfAsked()
            startCopyTestIfAsked()
            updateTimedNotices()
            refresh()
        }
    }

    /// The screen, and the notifications for problems that only the person can solve.
    func refresh() {
        objectWillChange.send()
        guard isStarted else { return }
        let change = notifier.update(problems, unknown: unknownProblems)
        for notice in change.give.sorted(by: { $0.rawValue < $1.rawValue }) { journal.note("notice given=\(notice.rawValue)") }
        for notice in change.take.sorted(by: { $0.rawValue < $1.rawValue }) { journal.note("notice over=\(notice.rawValue)") }
        noteBluetooth()
    }

    /// Bluetooth can be off for days, also over a new start of the app.
    private func noteBluetooth() {
        guard let collector, step == .collect else { return }
        let isOff = [.bluetoothUnavailable, .unauthorized].contains(collector.client.state)
        guard isOff || collector.bluetoothIsOn, isOff != (bluetoothOffSince != nil) else { return }
        bluetoothOffSince = isOff ? .now : nil
        updateTimedNotices()
    }

    var timedNotices: [TimedNotice: Date] {
        TimedNotice.dates(lastCopy: step == .collect ? lastPage ?? firstStart : nil, oldestWaiting: uploader?.oldestWaiting,
                          lastConfirmed: uploader?.lastConfirmed ?? firstStart, bluetoothOffSince: step == .collect ? bluetoothOffSince : nil, signature: signature)
    }

    /// Not at each change: this looks at all waiting pages.
    func updateTimedNotices() {
        freeSpace = FreeDisk.bytes(at: Storage.library)
        guard isStarted, ledger != nil else { return } // before that, it is not known what waits
        notifier.schedule(timedNotices)
    }

    /// Just after a start, and while something is being tried again, nobody can say if these are over.
    private var unknownProblems: Set<Notice> {
        var found: Set<Notice> = []
        if freeSpace == nil { found.formUnion([.storageFull, .storageLow]) }
        let client = collector?.client
        // Each read can set and clear the error of one page. Only a good sync ends the problem.
        if client?.lastOutcome?.succeeded != true { found.insert(.storedPages) }
        if hasFreeingNotice == nil { found.insert(.freeing) }
        if client?.state != .ready { found.insert(.pairing) }
        if collector?.bluetoothIsOn != true { found.insert(.addAgain) }
        return found
    }

    private var hasFreeingNotice: Bool? {
        Notice.freeing(hasProblem: freeingProblem != nil, isBusy: checkpointWasCut || collector?.isSyncing ?? false, wasRead: collector?.client.lastOutcome != nil)
    }
    /// The same for the screen: while the client works, only a problem that was there before.
    var shownFreeingProblem: String? { hasFreeingNotice ?? notifier.given.contains(.freeing) ? freeingProblem : nil }

    /// For the screen: the note is also there for a moment during each command, and that is no stop.
    var isShownAsStopped: Bool { isFreeingStopped && shownFreeingProblem != nil }

    var problems: Set<Notice> {
        var found: Set<Notice> = []
        if step == .stopIDDiffers { found.insert(.idDiffers) }
        if uploader?.wrongKey == true { found.insert(.wrongKey) }
        if let space = SpaceWatch.notice(free: freeSpace, before: notifier.given) { found.insert(space) }
        if collector?.client.pageVaultError != nil { found.insert(.storedPages) }
        if hasFreeingNotice == true { found.insert(.freeing) }
        if let collector, step == .collect {
            if collector.client.needsPairingReset { found.insert(.pairing) }
            // While Bluetooth is off, the system knows no accessory.
            if collector.client.needsAddingAgain, collector.bluetoothIsOn { found.insert(.addAgain) }
        }
        return found
    }

    var storedPages: Int { ledger?.recordCount ?? 0 }
    var lastPage: Date? { uploader?.newestPage }
    /// When this app ran for the first time.
    private var firstStart: Date {
        if let date = UserDefaults.standard.object(forKey: "Phone.firstStart") as? Date { return date }
        UserDefaults.standard.set(launchedAt, forKey: "Phone.firstStart")
        return launchedAt
    }
    private var bluetoothOffSince: Date? {
        get { UserDefaults.standard.object(forKey: "Phone.bluetoothOffSince") as? Date }
        set { UserDefaults.standard.set(newValue, forKey: "Phone.bluetoothOffSince") }
    }
}
