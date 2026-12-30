import Domain
import Foundation
import PendantKit
import UIKit

/// What the person does, and the talk with the Mac.
extension AppModel {
    func addPendant() {
        guard (step == .addPendant && !macCollects) || step == .collect else { return }
        problem = nil
        picker.show()
    }

    func syncNow() {
        journal.note("the person pressed Sync now")
        collector?.client.reconnectIfNeeded()
        collector?.syncIfNeeded(asked: true)
        lookForPagesSoon()
        uploader?.startAgain()
        Task { await askTheMac() }
    }

    func sendLog() {
        journal.note("the log was asked for")
        noteDevice()
        uploader?.startAgain()
    }

    /// What the start of the app asked for. Each use gives a line in the log.
    func takeRequest() {
        guard let request else { return }
        self.request = nil
        if let isOn = request.setFreeing {
            setFreeing(isOn, by: "a launch argument")
        }
        if let pages = request.freeTest {
            askForFreeTest(pages, byPerson: false)
        }
        if request.sendLog {
            journal.note("send log asked by a launch argument")
            sendLog()
        }
    }

    /// With iCloud, only when a Mac was found: before that, everything is only on this iPhone.
    var hasLink: Bool { uploader?.link.map { !$0.isICloud || cloud?.status != .waitsForMac } ?? false }

    /// Gives back what is wrong, or nil.
    func saveLink(_ text: String) -> String? {
        guard isStarted, let uploader else { return "The app cannot open its files yet. Try again in a minute." }
        guard let link = PhoneLinkCode(text) else {
            return "This is not a link code of the Pendant app. On the Mac, open Settings > iPhone and copy the code again."
        }
        do {
            try LinkStore.save(link)
        } catch {
            return "The link could not be saved in the Keychain."
        }
        journal.note("the person saved a link")
        ways = Ways()
        use(link, uploader)
        return nil
    }

    /// Nil: iCloud is off, and there is no code.
    private func use(_ link: PhoneLinkCode?, _ uploader: Uploader) {
        CloudPhone.choice = link?.isICloud == true
        ways.changed(toICloud: false)
        closeCloud() // one that only helped knows no other Mac
        if link?.isICloud == true { openCloud() }
        sounds.linkChanged()
        turn(to: link, uploader)
    }

    private func turn(to link: PhoneLinkCode?, _ uploader: Uploader) {
        uploader.link = link
        library.link = link
        uploader.startAgain(newKey: true) // it cancels what is on its way, also in iCloud
        if link?.isICloud != true { closeCloud() }
        lastAsked = nil
        macProblem = nil
        Task { await askTheMac() }
    }

    // MARK: The way to the Mac

    var usesICloud: Bool { uploader?.link?.isICloud == true }
    /// Not only as the help for Tailscale.
    var choseICloud: Bool { usesICloud && !ways.isHelping }
    /// The person has a link code, so iCloud can be the second way.
    var hasCode: Bool { uploader?.link != nil && !choseICloud }
    var iCloudMayHelp: Bool { Ways.mayHelp && CloudPhone.isAvailable }

    func setICloudHelp(_ isOn: Bool) {
        journal.note("the person let iCloud help=\(isOn)")
        Ways.mayHelp = isOn
        objectWillChange.send()
        keepTheWay()
    }

    /// One look at the rules in `Ways`: at each turn of the clock, and when iCloud says something new.
    func keepTheWay() {
        guard isStarted, let uploader, hasCode else { return }
        if !usesICloud, let since = ways.silentSince, let last = uploader.lastTailscaleAnswer, last > since { ways.isThere() } // an upload got through
        switch ways.step(isAllowed: iCloudMayHelp, status: cloud?.status) {
        case .nothing: break
        case .openICloud:
            guard let code = uploader.link else { return }
            journal.note("Tailscale is silent: iCloud is asked")
            openCloud(only: ways.mac, code: code)
        case .closeICloud: closeCloud()
        case .useICloud:
            journal.note("Tailscale is silent: iCloud helps")
            ways.changed(toICloud: true)
            lastAskedTailscale = .now
            turn(to: .iCloud, uploader)
        case .useCode:
            journal.note("iCloud cannot help any more status=\(cloud.map { "\($0.status)".prefix { $0 != "(" } } ?? "closed")")
            goBackToTailscale()
        }
        if ways.isHelping, Ways.mustAskAgain(onScreen: UIApplication.shared.applicationState == .active, last: lastAskedTailscale, at: .now) {
            lastAskedTailscale = .now
            Task { await askTailscale() }
        }
    }

    /// False when the code cannot be read now. Then the way stays.
    @discardableResult
    private func goBackToTailscale() -> Bool {
        guard let uploader, let code = try? LinkStore.load() else { return false }
        ways.changed(toICloud: false)
        turn(to: code, uploader)
        return true
    }

    private func askTailscale() async {
        guard let code = try? LinkStore.load() else { return }
        let answer: Result<HelloAnswer, MacError>
        do { answer = .success(try await makeClient(code).hello()) } catch { answer = .failure(error as? MacError ?? .problem("unknown")) }
        guard ways.isHelping, (try? LinkStore.load()) == code else { return } // the person changed the way meanwhile
        switch answer {
        case .success(let hello):
            journal.note("Tailscale answers again")
            if goBackToTailscale() { ways.answered(mac: hello.mac) }
        case .failure(.wrongKey): macRefusedTheCode()
        case .failure: break // it asks again
        }
    }

    /// Over Tailscale, or through iCloud with the mark of the code.
    private func macRefusedTheCode() {
        if ways.isHelping, !goBackToTailscale() { uploader?.keyWasRefused(); return } // `askTailscale` goes on
        ways.refused()
        macProblem = .wrongKey
        uploader?.keyWasRefused()
    }

    /// The switch. Without iCloud, the saved link code is used, when there is one. False: that did not work.
    @discardableResult
    func setWay(iCloud: Bool) -> Bool {
        guard isStarted, let uploader, iCloud != choseICloud else { return true }
        if iCloud {
            guard CloudPhone.isAvailable || cloud != nil else { return false }
            journal.note("the person chose iCloud")
            use(.iCloud, uploader)
            return true
        }
        do {
            let link = try LinkStore.load()
            Ways.mayHelp = false // off is off. There is a switch for the help alone
            journal.note("the person turned iCloud off, has a code=\(link != nil)")
            use(link, uploader)
        } catch { return false }
        return true
    }

    /// `only` and `code`: iCloud helps this link code, and only with this Mac.
    private func openCloud(only: String? = nil, code: PhoneLinkCode? = nil) {
        guard cloud == nil, let uploader, let cloud = makeCloud(only, code.map { CloudMark.of($0.key) }, turningCloud) else { return }
        cloud.note = { [weak self] in self?.journal.note($0) }
        cloud.uploaded = { [weak self, weak uploader] name, status, body, error, times in
            if status == 401, self?.ways.isHelping == true { self?.macRefusedTheCode() } // before `ended`, which sends again
            uploader?.ended(name, status: status, body: body, error: error, usedKey: nil, times: times)
        }
        cloud.handedOver = { [weak uploader] in uploader?.handedOver() }
        cloud.changed = { [weak self] in
            self?.objectWillChange.send()
            CloudPhone.freeTask { self?.keepTheWay() }
        }
        cloud.canSendAgain = { [weak self] in CloudPhone.freeTask { await self?.askTheMac() } }
        cloud.libraryCame = { [weak self] in await self?.library.libraryCame($0, madeAt: $1) }
        self.cloud = cloud
        uploader.cloud = cloud
        UIApplication.shared.registerForRemoteNotifications()
        startCloud()
    }

    /// Only after the stored pages are open: an answer that came before would find no list, and confirm nothing.
    func startCloud() {
        guard let cloud, ledger != nil else { return }
        let before = turningCloud
        turningCloud = CloudPhone.freeTask {
            await before?.value
            await cloud.start()
        }
    }

    private func closeCloud() {
        guard let cloud else { return }
        self.cloud = nil
        let before = turningCloud
        turningCloud = CloudPhone.freeTask { [weak uploader] in
            await before?.value
            await cloud.close()
            if uploader?.cloud === cloud { uploader?.cloud = nil }
        }
    }

    /// Something came through iCloud. iOS gives about 30 seconds.
    func cloudHasNews() async {
        start()
        for _ in 0..<40 where cloud != nil && ledger == nil { try? await Task.sleep(for: .milliseconds(500)) }
        await turningCloud?.value
        await cloud?.look()
        stayAwake()
    }

    func loadLink() {
        guard let uploader else { return }
        ways = .load()
        if CloudPhone.isFirstWay(choice: CloudPhone.choice, hasCode: true, isAvailable: CloudPhone.isAvailable) { return useICloud(uploader) }
        #if targetEnvironment(simulator)
        if let link = MadeUpStart.link.flatMap(PhoneLinkCode.init) { try? LinkStore.save(link) }
        #endif
        do {
            if let link = try LinkStore.load() {
                if ways.isHelping, let mac = ways.mac, iCloudMayHelp { return useICloud(uploader, only: mac, code: link) } // as before the new start
                ways.changed(toICloud: false)
                uploader.link = link
            } else if let link = try Takeover.link() {
                try LinkStore.save(link)
                uploader.link = link
                journal.note("the link of the test app was taken over")
            } else if CloudPhone.isFirstWay(choice: CloudPhone.choice, hasCode: false, isAvailable: CloudPhone.isAvailable) { // a new install: it sets itself up
                return useICloud(uploader)
            }
        } catch {
            noteFailure("the link could not be read from the Keychain")
        }
        library.link = uploader.link
    }

    private func useICloud(_ uploader: Uploader, only: String? = nil, code: PhoneLinkCode? = nil) {
        if code == nil { ways.changed(toICloud: false) }
        openCloud(only: only, code: code)
        uploader.link = .iCloud
        library.link = .iCloud
    }

    func askTheMacIfDue() {
        guard let uploader, uploader.link != nil else { return }
        let canHelp = hasCode && !usesICloud && iCloudMayHelp && ways.mac != nil
        // iOS tries an upload again for a day and says nothing.
        let isStuck = canHelp && uploader.bundlesWithIOS > 0 && uploader.lastAnswer.map { abs($0.timeIntervalSinceNow) >= 300 } ?? true
        let isTrouble = macProblem != nil || uploader.networkProblem != nil || uploader.isPausing || isStuck || (canHelp && library.problem != nil)
        let wantsName = hasCode && !usesICloud && iCloudMayHelp && ways.mustAskForTheName(last: lastAsked, at: .now)
        guard wantsName || MacAskPlan.mustAsk(isReady: uploader.macIsReady, isTrouble: isTrouble, onScreen: UIApplication.shared.applicationState == .active, iCloudCanHelp: canHelp,
                                 last: lastAsked, at: .now) else { return }
        Task { await askTheMac() }
    }

    /// Reads the Pendant ID of the Mac. This comes before everything else. While the stored pages are not open yet, their
    /// ID is not known: then this is called again when they are.
    func askTheMac() async {
        guard !askingTheMac, let ledger, let uploader, let link = uploader.link else { return }
        // Without a Mac or its key, the question would only give an error that says less than the state of the link.
        guard !link.isICloud || cloud?.status.canSend == true else { return }
        askingTheMac = true
        lastAsked = .now
        library.link = link
        let answer: Result<HelloAnswer, MacError>
        do { answer = .success(try await makeClient(link).hello()) } catch { answer = .failure(error as? MacError ?? .problem("unknown")) }
        askingTheMac = false
        // The person saved another link meanwhile.
        if let newer = uploader.link, newer != link { return await askTheMac() }
        defer { refresh() }
        switch answer {
        case .failure(let error):
            if error == .wrongKey, hasCode { return macRefusedTheCode() }
            macProblem = error
            if !usesICloud { if error.isAnswer { ways.isThere() } else { ways.wasSilent(at: .now) } }
            if error == .wrongKey { uploader.keyWasRefused() } else { noteFailure("hello failed: \(error)") }
        case .success(let hello):
            if !usesICloud { ways.answered(mac: hello.mac) }
            let id = hello.pendantID
            journal.hide(id)
            macProblem = nil
            if macCollects != hello.macCollects { journal.note("the Mac collects itself=\(hello.macCollects)") }
            macCollects = hello.macCollects
            let pageIDs = await Task.detached { Set(ledger.records.map(\.identity.deviceID)) }.value
            do {
                let result = try PendantIdentity.settle(PendantIDStore(folder: Storage.library), pageIDs: pageIDs, fromMac: id)
                journal.note("hello ok pendant-id=\(result)")
                let before = step
                UserDefaults.standard.set(result == .differs, forKey: Self.differsKey)
                uploader.isAllowed = result == .same
                if before == .getTheID || before == .stopIDDiffers || result == .differs { collect() }
            } catch {
                journal.note("the Pendant ID was not saved: \(ErrorKind.name(error))")
                problem = "The Pendant ID of the Mac could not be saved. Nothing is collected."
                return
            }
            uploader.macAnswered()
            #if targetEnvironment(simulator)
            MadeUpPagesForTheSimulator.store(in: ledger, pendantID: id)
            lookForPagesSoon()
            #endif
            uploader.hurry()
            uploader.sendLog()
            if uploader.isAllowed { library.refresh() }
        }
    }
}
