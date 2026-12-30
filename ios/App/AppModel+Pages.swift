import PendantKit
import UIKit

/// The stored pages: open them, look for new ones, and write about them before iOS suspends the app.
extension AppModel {
    /// Opens the stored pages and the list of what the Mac has, away from the main thread. Pages that arrive meanwhile wait
    /// in the Bluetooth client, and answers to uploads wait in iOS until the uploader makes its session.
    func openPages() {
        guard ledger == nil, !isOpening else { return }
        isOpening = true
        let time = ExtraTime("Open the stored pages") { [weak self] in
            self?.journal.note("opening the stored pages: iOS ended the extra time")
        }
        Task {
            defer { time.end() }
            let since = launchedAt
            let result = await Task.detached(priority: .userInitiated) {
                Result { try OpenedPages(vault: Storage.vault, confirmed: Storage.confirmedPages, since: since) }
            }.value
            isOpening = false
            switch result {
            case .success(let pages): opened(pages)
            case .failure(let error):
                openingProblem = "The stored pages cannot be opened (\(ErrorKind.name(error))). Nothing is sent. The app tries again."
                noteFailure("the stored pages could not be opened: \(ErrorKind.name(error))")
                tellTheSystem() // iOS keeps the events until there is a session
            }
            refresh()
        }
    }

    private func opened(_ pages: OpenedPages) {
        guard let uploader else { return }
        openingProblem = nil
        ledger = pages.ledger
        ledgerChange = pages.change
        quick.use(pages.ledger)
        uploader.start(ledger: pages.ledger, queue: pages.queue, newestPage: pages.newest?.receivedAt)
        startCloud()
        journal.note("pages ready after-ms=\(DeviceFacts.millisecondsSinceAppStarted) stored=\(pages.ledger.recordCount) waiting=\(uploader.waiting)"
            + (pages.newest.map { " newest=\($0.identity.pageIndex) stored-seconds-ago=\(Int(-$0.receivedAt.timeIntervalSinceNow))" } ?? ""))
        note(pages.sinceStart, pages.audio)
        lookForPagesSoon()
        looksForLocal()
        updateTimedNotices()
        if wasOpened, wentAway == nil, uploader.link != nil { Task { await askTheMac() } } else { askTheMacIfDue() }
    }

    /// The recordings that the Mac has not imported yet come from the stored pages.
    func looksForLocal() { if let ledger { library.lookAtPages(ledger) } }

    /// One look for all the packets of some seconds.
    func lookForPagesSoon() {
        guard ledger != nil, !willLook else { return }
        willLook = true
        Task {
            repeat { try? await Task.sleep(for: .seconds(PageLook.wait(last: lastLook, at: .now))) } while isLooking
            willLook = false
            await lookForPages()
        }
    }

    private func lookForPages() async {
        guard let ledger, let uploader else { return }
        isLooking = true
        lastLook = .now
        let (change, known) = (ledgerChange, uploader.known)
        let found = await Task.detached(priority: .userInitiated) { PageLook.look(ledger, change: change, known: known) }.value
        isLooking = false
        guard let found else { return }
        ledgerChange = found.change
        let new = uploader.add(found.new)
        guard !new.isEmpty else { return }
        note(new, found.audio)
        askTheMacIfDue()
        uploader.send()
        looksForLocal()
    }

    private func note(_ new: [PendantPageRecord], _ audio: NewestAudio?) {
        guard !new.isEmpty else { return }
        if let line = group.add(new.map { .init(number: $0.identity.pageIndex, date: $0.receivedAt) }, audio: audio, at: .now) { journal.note(line) }
        stayAwake()
    }

    // MARK: Before iOS suspends the app

    /// Writes what is only in memory.
    func writeNotes() {
        lastWrite = .now
        if let line = group.finish(at: .now) { journal.note(line) }
        uploader?.noteTally()
        updateTimedNotices()
    }

    /// In the background: asks iOS for the few seconds that are needed to look up the new pages and to write the lines.
    func stayAwake() {
        lastEvent = .now
        let app = UIApplication.shared
        guard awake == nil, app.applicationState != .active else { return }
        let time = ExtraTime("Write the log") { [weak self] in
            self?.writeNotes()
            self?.awake = nil
        }
        awake = time
        Task {
            while awake === time, app.applicationState != .active {
                try? await Task.sleep(for: .seconds(1))
                if BeforeSleep.isOver(lastEvent: lastEvent, isBusy: willLook || isLooking || askingTheMac, remaining: app.backgroundTimeRemaining, at: .now) {
                    uploader?.send(isLeaving: true)
                    await uploader?.settled()
                    updateTimedNotices()
                    if BeforeSleep.mayWrite(last: lastWrite, at: .now) { writeNotes() }
                    uploader?.sendLog()
                    await uploader?.settled()
                    break
                }
            }
            time.end()
            if awake === time { awake = nil }
        }
    }
}
