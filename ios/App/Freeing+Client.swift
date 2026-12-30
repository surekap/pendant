import Foundation
import PendantKit

/// The only place where the freeing of the Pendant is connected to the Bluetooth client.
extension AppModel {
    func connectFreeing(to collector: Collector) {
        collector.wantsFreeing = { [weak self] in self?.wantsFreeing ?? false }
        collector.wantsCheckpoints = { [weak self] in self?.checkpointsAreOn ?? false }
        collector.readBegins = { [weak self] in self?.readBegins() }
        collector.checkpointEnded = { [weak self] in self?.checkpointEnded($0) }
        collector.client.onWrongFreeing = { [weak self] in self?.freeingWentWrong() }
        collector.mayFree = { [weak self] page, hash in self?.mayFree(page, hash) ?? false }
    }

    /// Not while a test during a copy waits: it needs the pages that are on the Pendant now.
    var wantsFreeing: Bool { freeing.isOn && copyTestAsked == nil }

    // MARK: Checkpoints

    var checkpointsAreOn: Bool { CheckpointRule.isOn(freeing: wantsFreeing, testPassed: checkpointTestPassed, isStopped: isFreeingStopped) }

    /// The same for the screen, which must not change during each command.
    var showsCheckpoints: Bool { CheckpointRule.isOn(freeing: wantsFreeing, testPassed: checkpointTestPassed, isStopped: isShownAsStopped) }

    /// This read asks for the result of a command that was cut off. If the note is still there after it, that is a problem.
    func readBegins() {
        checkpointWasCut = false
    }

    /// `outcome` is the one of `PendantCheckpoint`.
    func checkpointEnded(_ outcome: String) {
        checkpointWasCut = outcome == "unknown" && collector?.client.state != .ready
        if outcome == "wrong" { freeingWentWrong() }
    }

    /// Then the last test during a copy says nothing any more. The person must do both tests again.
    func freeingWentWrong() {
        guard checkpointTestPassed else { return }
        checkpointTestPassed = false
        journal.note("checkpoints off: the Pendant did not do what it was asked")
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

    /// The first test did not go well yet, or the freeing stopped after it.
    var needsFreeTest: Bool { !freeingTestPassed || isShownAsStopped }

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
        guard wantsFreeing, !isFreeingStopped, !hasClash, let collector, collector.client.freeingBlock == nil, collector.isDueForFreeing(at: .now) else { return }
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

    /// Asked again just before the command, so a test that already runs stops too.
    /// Only the hash of the Mac counts here, never the rule for a long trip.
    func gateOfTests(_ confirmed: @escaping @MainActor (PendantPageIdentity) -> String?) -> @MainActor (PendantPageIdentity, String) -> Bool {
        { [weak self] page, hash in self != nil && confirmed(page) == hash }
    }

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
            let gate = gateOfTests(uploader.confirmedHash)
            let result = await collector.testFreeing(through: last) { [weak self] page, hash in self?.freeing.isOn == false && gate(page, hash) }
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

    // MARK: The test during a copy

    /// Only the person asks for it, and only after the first test.
    func askForCopyTest() {
        copyTestResult = nil
        guard freeingTestPassed, !isShownAsStopped else { return refuseCopyTest("The test with \(FreeingTestPlan.usual) pages must go well first.") }
        journal.note("copy test asked")
        if let used = collector?.client.deviceStatus?.usedPages, let refusal = CheckpointRule.refusal(onPendant: used) { return refuseCopyTest(refusal) }
        setCopyTest(.now)
        startCopyTestIfAsked()
    }

    func cancelCopyTest() { if !copyTestRuns { setCopyTest(nil) } }

    private func refuseCopyTest(_ reason: String) {
        journal.note("copy test refused: \(reason)")
        setCopyTest(nil)
        copyTestResult = reason
    }

    /// Runs one time, when the Pendant is connected and no other read runs. The Pendant is then read from its oldest page on.
    /// Nobody waits for it: meanwhile the pages must go to the Mac.
    func startCopyTestIfAsked() {
        guard let asked = copyTestAsked, !copyTestRuns else { return }
        guard (0..<FreeingTestRequest.lasts).contains(Date.now.timeIntervalSince(asked)) else { return refuseCopyTest("The test waited too long. Press the button again.") }
        guard let collector, let uploader, collector.client.state == .ready else { return copyTestWaits = "the Pendant is not connected" }
        guard !collector.isSyncing else { return copyTestWaits = "the Pendant is being read" }
        guard mayTurnOnFreeing else { return refuseCopyTest("Freeing has stopped, so the test did not run.") }
        guard let used = collector.client.deviceStatus?.usedPages else {
            collector.client.requestDeviceStatus()
            return copyTestWaits = "the state of the Pendant is not known"
        }
        if let refusal = CheckpointRule.refusal(onPendant: used) { return refuseCopyTest(refusal) }
        copyTestRuns = true
        Task {
            await runCopyTest(collector, uploader, onPendant: used)
            copyTestRuns = false
            refresh()
        }
    }

    private func runCopyTest(_ collector: Collector, _ uploader: Uploader, onPendant used: Int) async {
        journal.note("copy test start pages-asked=\(FreeingTestPlan.usual) on-pendant=\(used)")
        let result = await collector.testDuringCopy(pages: FreeingTestPlan.usual, mayFree: gateOfTests(uploader.confirmedHash))
        guard let result else { return } // another read was faster, and the test waits for its end
        setCopyTest(nil)
        if result.sent { checkpointTestPassed = result.wentAsAsked }
        journal.note("copy test end sent=\(result.sent) went-as-asked=\(result.wentAsAsked) through=\(result.askedThrough) message=\(PhoneText.of(result.message))")
        copyTestResult = result.wentAsAsked
            ? "The test during a copy went well. With the first switch on, a copy now keeps its progress when the connection ends."
            : "The test during a copy did not go well. \(PhoneText.of(result.message))"
        uploader.sendLog(now: true)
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
