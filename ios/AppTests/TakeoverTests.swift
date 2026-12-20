import Domain
import PendantKit
import XCTest
@testable import Pendant

/// The whole start over the container of the test app. It uses the real places of the app, which is safe only in a
/// simulator that is made for the tests.
@MainActor
final class TakeoverTests: XCTestCase {
    func testTheAppGoesOnWhereTheTestAppStopped() async throws {
        // What the test app leaves: its ID, pages, remembered Pendant, address, key, and its list of confirmed pages.
        let defaults = UserDefaults.standard, old = Storage.notes.deletingLastPathComponent().appendingPathComponent("PhoneTest", isDirectory: true)
        try Storage.prepare()
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        let store = PendantIDStore(folder: Storage.library)
        let id = try store.saved() ?? store.resolve(vaultIDs: [], connected: UUID().uuidString)
        let ledger = try PendantPageLedger.shared(rootURL: Storage.vault), before = ledger.recordCount
        let pages = try (9_000..<9_030).map { index in
            let page = PendantPageIdentity(deviceID: id, sessionID: "1", runID: "2", sequence: index, pageIndex: index)
            _ = try ledger.ingest(MadeUpPage.data(at: .now), for: page)
            return try XCTUnwrap(ledger.record(for: page))
        }
        try Data(pages.map { "\($0.identity.stableKey) \($0.rawPageHash)\n" }.joined().utf8).write(to: old.appendingPathComponent("confirmed-pages"))
        defaults.set(UUID().uuidString, forKey: "LessLimitless.rememberedPeripheral")
        defaults.set("100.64.0.1:8765", forKey: "PhoneTest.receiverAddress")
        let key = String(repeating: "0f", count: 32)
        let item: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: Takeover.keyService, kSecAttrAccount: "key"]
        SecItemDelete(item as CFDictionary)
        XCTAssertEqual(SecItemAdd(item.merging([kSecValueData: Data(key.utf8)]) { $1 } as CFDictionary, nil), errSecSuccess)
        LinkStore.delete(account: "mac")
        let mine = ["Phone.macIsReady", "Phone.idDiffers", "Phone.wrongKey", "PhoneTest.receiverAddress", "LessLimitless.rememberedPeripheral"]
        mine[..<3].forEach(defaults.removeObject)
        try? FileManager.default.removeItem(at: Storage.confirmedPages)
        defer {
            SecItemDelete(item as CFDictionary)
            LinkStore.delete(account: "mac")
            mine.forEach(defaults.removeObject)
            for file in [old, Storage.confirmedPages] { try? FileManager.default.removeItem(at: file) }
        }

        nonisolated(unsafe) var sent = 0
        FakeMac.headers = [:]
        FakeMac.answer = { _, body in sent += 1; return FakeMac.store(body) }
        var uploader: Uploader?
        let model = AppModel(isUnlocked: { true }, request: LaunchRequest(), makeUploader: { journal in
            let new = Uploader(journal: journal, makeSession: { URLSession(configuration: FakeMac.settings, delegate: $0, delegateQueue: .main) })
            uploader = new
            return new
        })
        model.launched(forBluetooth: true)
        XCTAssertEqual(model.step, .collect, "no setup screen")
        XCTAssertEqual(uploader?.link, PhoneLinkCode(host: "100.64.0.1", port: 8765, key: key))
        XCTAssertFalse(model.freeing.isOn)
        for _ in 0..<250 where model.ledger == nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(uploader?.waiting, before + 30, "the receiver of the test app confirmed nothing")
        XCTAssertNil(uploader?.confirmedHash(pages[0].identity))
        XCTAssertEqual(sent, 0, "the Pendant app on the Mac did not answer yet")
        uploader?.macAnswered()
        uploader?.hurry()
        for _ in 0..<250 where uploader?.waiting != 0 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(uploader?.confirmedHash(pages[0].identity), pages[0].rawPageHash)
    }
}
