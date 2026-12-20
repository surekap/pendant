import PendantKit
import XCTest
@testable import PendantPhoneTest

final class ReceiverSettingsTests: XCTestCase {
    func testOnlyTailscaleAddressesAreAccepted() {
        for good in ["100.64.0.1:8765", " http://100.127.255.254:8765/ ", "100.100.1.2"] {
            XCTAssertNotNil(ReceiverAddress(good, allowsLoopback: false), good)
        }
        for bad in ["100.63.255.255:8765", "100.128.0.1:8765", "192.168.1.2:8765", "127.0.0.1:8765", "8.8.8.8", "", "example.com:8765",
                    "https://100.64.0.1:8765", "100.64.0.1:0", "100.64.0.1:70000", "100.64.0.1:8765/x", "100.064.0.1:8765", "100.64.1:8765",
                    "100.64.0.1@example.com:8765", "user@100.64.0.1:8765", "100.64.0.1:+80", "100.64.0.1.example.com", "٣.64.0.1"] {
            XCTAssertNil(ReceiverAddress(bad, allowsLoopback: false), bad)
        }
        XCTAssertNotNil(ReceiverAddress("127.0.0.1:8765", allowsLoopback: true))
        XCTAssertNil(ReceiverAddress("127.0.0.2:8765", allowsLoopback: true))
    }

    func testThePathOfAPage() throws {
        let page = try MadeUpPages().page(12)
        let address = try XCTUnwrap(ReceiverAddress("100.64.0.1", allowsLoopback: false))
        XCTAssertEqual(address.page(page.identity).absoluteString, "http://100.64.0.1:8765/pages/1/2/12-12.raw")
        XCTAssertEqual(address.hello.absoluteString, "http://100.64.0.1:8765/hello")
        XCTAssertEqual(ReceiverAddress(address.text, allowsLoopback: false), address)
    }

    func testTheKeyLooksLikeAKey() {
        let key = String(repeating: "0f", count: 32)
        XCTAssertEqual(ReceiverKey.clean(" \(key)\n"), key)
        for bad in ["", "abc", key + "0", String(repeating: "zz", count: 32)] { XCTAssertNil(ReceiverKey.clean(bad)) }
    }

    func testTheKeychainKeepsTheKeyOnThisDeviceAfterTheFirstUnlock() throws {
        let account = "test-\(UUID().uuidString)", made = String(repeating: "0f", count: 32)
        defer { ReceiverKey.delete(account: account) }
        XCTAssertNil(try ReceiverKey.load(account: account))
        try ReceiverKey.save("old", account: account)
        try ReceiverKey.save(made, account: account)
        XCTAssertEqual(try ReceiverKey.load(account: account), made)
        XCTAssertEqual(ReceiverKey.protection(account: account), kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
    }

    func testTheInfoPlistAndTheAppAgree() throws {
        let info = try XCTUnwrap(Bundle.main.infoDictionary)
        XCTAssertEqual(info["NSAccessorySetupBluetoothServices"] as? [String], [PendantUUIDs.audioService])
        XCTAssertEqual(info["UIBackgroundModes"] as? [String], ["bluetooth-central"])
        let transport = try XCTUnwrap(info["NSAppTransportSecurity"] as? [String: Any])
        XCTAssertNil(transport["NSAllowsArbitraryLoads"])
        XCTAssertNotEqual(Bundle.main.bundleIdentifier, "capital.sureka.pendant")
    }
}
