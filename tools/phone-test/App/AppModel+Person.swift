import Foundation
import PendantKit

/// What the person does, and the first talk with the Mac.
extension AppModel {
    func addPendant() {
        guard step == .addPendant || step == .collect else { return }
        problem = nil
        Task {
            let allowed = await Notifier.askPermission()
            journal.note("notifications allowed=\(allowed)")
            picker.show()
        }
    }

    func syncNow() {
        journal.note("the person pressed Sync now")
        collector?.client.reconnectIfNeeded()
        collector?.syncIfNeeded(asked: true)
        lookForPagesSoon()
        uploader?.startAgain()
    }

    func sendLog() {
        journal.note("the person pressed Send log")
        noteDevice()
        uploader?.startAgain()
    }

    var savedAddress: String { !isStarted ? "" : UserDefaults.standard.string(forKey: Self.addressKey) ?? "" }

    /// Gives back what is wrong, or nil. An empty key keeps the saved one.
    func saveReceiver(address typed: String, key typedKey: String) -> String? {
        guard isStarted, let uploader else { return "The app cannot open its files yet. Try again in a minute." }
        guard let address = ReceiverAddress(typed) else {
            return "This is not a Tailscale address. It must look like 100.64.0.1:8765, between 100.64.0.0 and 100.127.255.255."
        }
        do {
            if typedKey.isEmpty {
                guard try ReceiverKey.load() != nil else { return "Type the key too." }
            } else {
                guard let key = ReceiverKey.clean(typedKey) else { return "The key has 64 characters, 0 to 9 and a to f. Copy it again." }
                try ReceiverKey.save(key)
            }
        } catch {
            return "The key could not be saved in the Keychain."
        }
        UserDefaults.standard.set(address.text, forKey: Self.addressKey)
        journal.note("the person saved the receiver")
        loadReceiver()
        uploader.startAgain(newKey: !typedKey.isEmpty)
        Task { await askTheMac() }
        return nil
    }

    func loadReceiver() {
        guard let uploader else { return }
        do {
            uploader.receiver = if let address = ReceiverAddress(savedAddress), let key = try ReceiverKey.load() { (address, key) } else { nil }
        } catch {
            journal.note("the key could not be read from the Keychain")
        }
    }

    /// Reads the Pendant ID of the Mac. This comes before everything else. While the stored pages are not open yet, their
    /// ID is not known: then this is called again when they are.
    func askTheMac() async {
        guard !askingTheMac, let ledger, let uploader, let receiver = uploader.receiver else { return }
        askingTheMac = true
        let answer = await MacHello.ask(receiver.address, key: receiver.key)
        askingTheMac = false
        // The person saved another address or key meanwhile.
        if let newer = uploader.receiver, newer != receiver { return await askTheMac() }
        defer { refresh() }
        switch answer {
        case .wrongKey:
            uploader.keyWasRefused()
            problem = nil
        case .problem(let kind):
            journal.note("hello failed: \(kind)")
            problem = "The Mac does not answer (\(kind)). Is Tailscale on, and does the receiver run on the Mac?"
        case .id(let id):
            journal.hide(id)
            uploader.macAnswered()
            problem = nil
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
            }
            #if targetEnvironment(simulator)
            MadeUpPagesForTheSimulator.store(in: ledger, pendantID: id)
            lookForPagesSoon()
            #endif
            uploader.send()
            uploader.sendLog()
        }
    }
}
