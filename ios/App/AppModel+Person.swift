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
            askForFreeTest(pages, by: "a launch argument")
        }
        if request.sendLog {
            journal.note("send log asked by a launch argument")
            sendLog()
        }
    }

    var hasLink: Bool { uploader?.link != nil }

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
        uploader.link = link
        uploader.startAgain(newKey: true)
        lastAsked = nil
        Task { await askTheMac() }
        return nil
    }

    func loadLink() {
        guard let uploader else { return }
        #if targetEnvironment(simulator)
        if let link = MadeUpStart.link.flatMap(PhoneLinkCode.init) { try? LinkStore.save(link) }
        #endif
        do {
            if let link = try LinkStore.load() {
                uploader.link = link
            } else if let link = try Takeover.link() {
                try LinkStore.save(link)
                uploader.link = link
                journal.note("the link of the test app was taken over")
            }
        } catch {
            noteFailure("the link could not be read from the Keychain")
        }
        library.link = uploader.link
    }

    func askTheMacIfDue() {
        guard let uploader, uploader.link != nil else { return }
        let isTrouble = macProblem != nil || uploader.networkProblem != nil || uploader.isPausing
        guard MacAskPlan.mustAsk(isReady: uploader.macIsReady, isTrouble: isTrouble, onScreen: UIApplication.shared.applicationState == .active,
                                 last: lastAsked, at: .now) else { return }
        Task { await askTheMac() }
    }

    /// Reads the Pendant ID of the Mac. This comes before everything else. While the stored pages are not open yet, their
    /// ID is not known: then this is called again when they are.
    func askTheMac() async {
        guard !askingTheMac, let ledger, let uploader, let link = uploader.link else { return }
        askingTheMac = true
        lastAsked = .now
        library.link = link
        let answer: Result<HelloAnswer, MacError>
        do { answer = .success(try await MacClient(link).hello()) } catch { answer = .failure(error as? MacError ?? .problem("unknown")) }
        askingTheMac = false
        // The person saved another link meanwhile.
        if let newer = uploader.link, newer != link { return await askTheMac() }
        defer { refresh() }
        switch answer {
        case .failure(let error):
            macProblem = error
            if error == .wrongKey { uploader.keyWasRefused() } else { noteFailure("hello failed: \(error)") }
        case .success(let hello):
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
