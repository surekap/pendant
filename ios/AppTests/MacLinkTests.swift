import Domain
import PendantKit
import XCTest
@testable import Pendant

final class MacLinkTests: XCTestCase {
    private let link = PhoneLinkCode(host: "100.64.0.1", port: 8765, key: String(repeating: "0f", count: 32))

    func testTheAddresses() {
        XCTAssertEqual(link.pages.absoluteString, "http://100.64.0.1:8765/v1/pages")
        XCTAssertEqual(link.audio(UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!).absoluteString, "http://100.64.0.1:8765/v1/audio/00000000-0000-0000-0000-00000000000A")
        let request = link.request(link.library)
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData, "or the cache hides a 304")
    }

    func testTheKeychainKeepsTheLinkOnThisDeviceAfterTheFirstUnlock() throws {
        let account = "test-\(UUID().uuidString)"
        defer { LinkStore.delete(account: account) }
        XCTAssertNil(try LinkStore.load(account: account))
        try LinkStore.save(PhoneLinkCode(host: "100.64.0.2", port: 1, key: link.key), account: account)
        try LinkStore.save(link, account: account)
        XCTAssertEqual(try LinkStore.load(account: account), link)
        XCTAssertEqual(LinkStore.protection(account: account), kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
    }

    func testTheInfoPlistAndTheAppAgree() throws {
        let info = try XCTUnwrap(Bundle.main.infoDictionary)
        XCTAssertEqual(info["UIBackgroundModes"] as? [String], ["audio", "bluetooth-central", "remote-notification"])
        XCTAssertNil(CloudRights(info: info), "only a build with the rights in its signature may have these")
        XCTAssertEqual(info["CFBundleDisplayName"] as? String, "Chinwaggle")
        XCTAssertNotNil(info["NSCameraUsageDescription"])
        let transport = try XCTUnwrap(info["NSAppTransportSecurity"] as? [String: Any])
        XCTAssertNil(transport["NSAllowsArbitraryLoads"])
        XCTAssertNotEqual(Bundle.main.bundleIdentifier, "capital.sureka.pendant")
    }

    // MARK: Over the test app

    private func oldApp(_ address: String?, _ key: String?) throws -> (UserDefaults, String) {
        let name = "test-\(UUID().uuidString)", defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        if let address { defaults.set(address, forKey: "PhoneTest.receiverAddress") }
        if let key {
            let item: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: name, kSecAttrAccount: "key", kSecValueData: Data(key.utf8),
                                         kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
            XCTAssertEqual(SecItemAdd(item as CFDictionary, nil), errSecSuccess)
            addTeardownBlock { SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrService: name] as CFDictionary) }
        }
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        return (defaults, name)
    }

    func testTheLinkOfTheTestAppIsTakenOver() throws {
        XCTAssertEqual(Takeover.keyService, "capital.sureka.pendant.phonetest.receiver")
        let (defaults, service) = try oldApp("100.64.0.1:8765", link.key.uppercased())
        XCTAssertEqual(try Takeover.link(defaults: defaults, service: service), link)
    }

    func testWithoutTheTestAppThereIsNoLink() throws {
        for (address, key) in [(nil, nil), ("100.64.0.1:8765", nil), (nil, link.key), ("192.168.1.2:8765", link.key), ("100.64.0.1:8765", "short")] {
            let (defaults, service) = try oldApp(address, key)
            XCTAssertNil(try Takeover.link(defaults: defaults, service: service))
        }
    }

    @MainActor func testTheNamesOfTheSystemAreThoseOfTheTestApp() {
        XCTAssertEqual(Uploader.identifier, "capital.sureka.pendant.phonetest.uploads")
        XCTAssertNotEqual(Storage.notes.lastPathComponent, "PhoneTest", "its list of confirmed pages must never be read")
        XCTAssertTrue(Storage.vault.path.hasSuffix("/Pendant/RawPageVault"))
    }

    func testTheArgumentsOfAStart() {
        XCTAssertTrue(LaunchRequest(["app"]).isEmpty)
        let all = LaunchRequest(["app", "--free-test", "5", "--set-freeing", "on", "--send-log"])
        XCTAssertEqual(all.freeTest, 5)
        XCTAssertEqual(all.setFreeing, true)
        XCTAssertTrue(all.sendLog)
        XCTAssertEqual(LaunchRequest(["--set-freeing", "off"]).setFreeing, false)
        for bad in [["--free-test"], ["--free-test", "0"], ["--free-test", "51"], ["--free-test", "-1"], ["--free-test", "all"], ["--set-freeing"], ["--set-freeing", "yes"]] {
            XCTAssertTrue(LaunchRequest(bad).isEmpty, "\(bad)")
        }
    }

    func testTheMacIsAskedAgainByItself() {
        let now = Date.now
        func ask(_ ready: Bool, _ trouble: Bool, _ screen: Bool, _ last: TimeInterval?) -> Bool {
            MacAskPlan.mustAsk(isReady: ready, isTrouble: trouble, onScreen: screen, last: last.map { now.addingTimeInterval(-$0) }, at: now)
        }
        XCTAssertTrue(ask(false, false, false, nil))
        XCTAssertFalse(ask(false, true, true, 20))
        XCTAssertTrue(ask(false, true, true, 60))
        XCTAssertTrue(ask(true, true, true, 60))
        XCTAssertFalse(ask(true, true, false, 60), "the uploads try again by themselves")
        XCTAssertFalse(ask(true, false, true, 60))
        func inBackground(_ last: TimeInterval) -> Bool {
            MacAskPlan.mustAsk(isReady: true, isTrouble: true, onScreen: false, iCloudCanHelp: true, last: now.addingTimeInterval(-last), at: now)
        }
        XCTAssertFalse(inBackground(600))
        XCTAssertTrue(inBackground(900), "somebody must see that Tailscale is silent")
    }
}
