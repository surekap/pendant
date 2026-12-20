import Foundation
import PendantKit

/// The only place where the freeing of the Pendant is connected to the Bluetooth client.
extension AppModel {
    func connectFreeing(to collector: Collector) {
        collector.wantsFreeing = { [weak self] in self?.freeing.isOn ?? false }
        collector.mayFree = { [weak self] page, hash in self?.mayFree(page, hash) ?? false }
    }

    // MARK: The switches

    /// The client leaves this note when the Pendant did not show that it did exactly what it was asked.
    var isFreeingStopped: Bool { freeingStoppedAt != nil }
    private var freeingStoppedAt: Date? {
        let path = Storage.vault.appendingPathComponent("freeing-stopped.json").path
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        return (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date ?? .distantFuture
    }

    /// Only after a test that went as asked.
    var mayTurnOnFreeing: Bool { freeingTestPassed && !isFreeingStopped }

    /// After a start: what was saved counts only when a test allowed it.
    func loadFreeing() {
        freeing = FreeingSettings(.standard)
        guard freeing.isOn, !freeingTestPassed else { return }
        freeing.isOn = false
        saveFreeing(by: "the app, because no test went as asked")
    }

    /// False when it must stay off.
    @discardableResult
    func setFreeing(_ isOn: Bool, by whom: String) -> Bool {
        guard !isOn || mayTurnOnFreeing else {
            journal.note("freeing stays off: test-passed=\(freeingTestPassed) stopped=\(isFreeingStopped) asked-by=\(whom)")
            return false
        }
        freeing.isOn = isOn
        saveFreeing(by: whom)
        return true
    }

    /// The rule for a long trip. Only the person can turn it on.
    func setFreeingWithoutMac(_ isOn: Bool) {
        freeing.alsoWithoutMac = isOn
        saveFreeing(by: "the person")
    }

    private func saveFreeing(by whom: String) {
        freeing.save(.standard)
        journal.note("freeing on=\(freeing.isOn) also-without-the-mac=\(freeing.alsoWithoutMac) set-by=\(whom)")
    }

    // MARK: The gate

    /// `hash` is the one of the page file, which the client has just read from the disk.
    private func mayFree(_ page: PendantPageIdentity, _ hash: String) -> Bool {
        FreeingGate(settings: freeing, lastAnswer: uploader?.lastAnswer, usedPages: collector?.client.deviceStatus?.usedPages)
            .mayFree(stored: hash, confirmed: uploader?.confirmedHash(page), at: .now)
    }

    /// Space becomes free only at a sync, and there is one sync for each connection. On a long connection, this adds one
    /// now and then, but only when the oldest page may go.
    func syncToFreeIfDue() async {
        guard freeing.isOn, !isFreeingStopped, !hasClash, let collector, collector.client.freeingBlock == nil, collector.isDueForFreeing(at: .now) else { return }
        // The look goes over all stored pages.
        guard lastFreeingLook.map({ abs($0.timeIntervalSinceNow) >= 600 }) ?? true else { return }
        guard let oldest = collector.client.deviceStatus?.oldestFlashPage else { return collector.client.requestDeviceStatus() }
        guard let ledger else { return }
        lastFreeingLook = .now
        let pages = await Task.detached { ledger.records.filter { $0.identity.pageIndex == oldest } }.value
        guard !pages.isEmpty, pages.allSatisfy({ mayFree($0.identity, $0.rawPageHash) }) else { return }
        journal.note("sync to free space")
        collector.syncIfNeeded(asked: true)
    }

    // MARK: The test

    /// One use of the launch argument, or one press of the button, gives one test.
    func askForFreeTest(_ pages: Int, byPerson: Bool) {
        let request = FreeingTestRequest(pages: pages, asked: .now, isByPerson: byPerson)
        journal.note("free test asked by=\(byPerson ? "the person" : "a launch argument") pages=\(pages)")
        guard !request.isForbidden(stopped: freeingStoppedAt) else { return journal.note("free test refused: freeing has stopped, and only the person can test again") }
        freeTest = request
        freeTestWaits = nil
        collector?.client.requestDeviceStatus()
    }

    /// Runs the test when everything is ready. The request is gone before the test begins, so it never runs a second time,
    /// whatever the result is.
    func runFreeTestIfAsked() async {
        guard let request = freeTest else { return }
        func wait(_ reason: String) {
            freeTestWaits = reason
            noteFailure("free test waits: \(reason)")
        }
        guard !request.isOver(at: .now) else {
            freeTest = nil
            return journal.note("free test given up: it waited too long. last reason: \(freeTestWaits ?? "none")")
        }
        guard !request.isForbidden(stopped: freeingStoppedAt) else {
            freeTest = nil
            return journal.note("free test given up: freeing has stopped, and only the person can test again")
        }
        guard !freeing.isOn else { return wait("the switch that frees the space is on") }
        guard let collector, let uploader, let ledger else { return wait("the stored pages are not open yet") }
        guard collector.client.state == .ready else { return wait("the Pendant is not connected") }
        guard !collector.isSyncing else { return wait("the Pendant is being read") }
        guard let newestRead = collector.newestOfFullSync else { return wait("the Pendant was not read completely on this connection") }
        defer { if freeTest != nil { collector.client.requestDeviceStatus() } } // for the next look
        guard let status = collector.client.deviceStatus, let oldest = status.oldestFlashPage, let used = status.usedPages else { return wait("the state of the Pendant is not known") }
        let records = await Task.detached { Dictionary(grouping: ledger.records, by: \.identity.pageIndex) }.value
        switch FreeingTestPlan.decide(count: request.pages, oldest: oldest, used: used, newestRead: newestRead, isConfirmed: { index in
            // An old page can have the same number. Then all of them must be confirmed.
            records[index].map { $0.allSatisfy { uploader.confirmedHash($0.identity) == $0.rawPageHash } } ?? false
        }) {
        case .wait(let reason): wait(reason)
        case .free(let last):
            guard freeTest == request, !freeing.isOn, !request.isForbidden(stopped: freeingStoppedAt) else { return }
            freeTest = nil
            freeTestWaits = nil
            journal.note("free test start pages-asked=\(request.pages) oldest=\(oldest) through=\(last) on-pendant=\(used)")
            // Only the hash of the Mac counts here, never the rule for a long trip.
            let result = await collector.testFreeing(through: last) { [weak self] page, hash in self?.freeing.isOn == false && uploader.confirmedHash(page) == hash }
            guard let result else { return journal.note("free test did not run: the Pendant was being read") }
            if result.sent { freeingTestPassed = result.wentAsAsked }
            func text(_ value: Int?) -> String { value.map(String.init) ?? "unknown" }
            journal.note("free test end pages-asked=\(request.pages) sent=\(result.sent) went-as-asked=\(result.wentAsAsked) "
                + "oldest-before=\(text(result.oldestBefore)) oldest-after=\(text(result.oldestAfter)) used-before=\(text(result.usedBefore)) used-after=\(text(result.usedAfter)) "
                + "message=\(PhoneText.of(result.message))")
            freeTestResult = result.wentAsAsked ? "The last test went well: the Pendant freed exactly \(request.pages) pages." : "The last test did not go well. \(PhoneText.of(result.message))"
            refresh()
            uploader.sendLog(now: true)
        }
    }

    // MARK: For the screen

    /// Why the space of the Pendant is not freed, in plain words.
    var freeingProblem: String? {
        if isFreeingStopped || collector?.client.freeingBlock == .stopped {
            return "The Pendant did not confirm that it freed exactly what it was asked. So nothing more is freed. The audio on this iPhone is not touched. Press Test again in the part Space."
        }
        if case .unreadablePage(let index) = collector?.client.freeingBlock {
            return "The Pendant cannot read its page \(index), and this iPhone does not have it. So this page and all later ones stay on the Pendant."
        }
        return nil
    }

    /// Two different pages with one number stop the freeing until a person has seen it. Both stay on this iPhone.
    func releaseClash() {
        guard let client = collector?.client else { return }
        Task {
            do {
                journal.note("the person accepted pages with the same number=\(try await client.releaseConflictingPages())")
                collector?.syncIfNeeded(asked: true)
            } catch {
                journal.note("pages with the same number could not be released: \(ErrorKind.name(error))")
                problem = "That could not be done. Try again later."
            }
        }
    }
}
