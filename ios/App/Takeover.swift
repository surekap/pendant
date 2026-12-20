import Domain
import Foundation
import Security

/// The app can be installed over the test app ("Pendant Test", with the same bundle ID). Then it goes on without a question:
/// the pages, the Pendant ID, the remembered Pendant and the accessory have the same places in both apps. The address and
/// the key of the Mac are taken over here. What the test app saved stays as it is.
enum Takeover {
    static let addressKey = "PhoneTest.receiverAddress"
    static let keyService = "capital.sureka.pendant.phonetest.receiver"

    /// Nil when the test app was not there.
    static func link(defaults: UserDefaults = .standard, service: String = keyService) throws -> PhoneLinkCode? {
        guard let address = defaults.string(forKey: addressKey), let key = try key(service) else { return nil }
        let parts = address.split(separator: ":").map(String.init)
        guard parts.count == 2, let port = Int(parts[1]) else { return nil }
        // Read again as a link code, with all its checks.
        return PhoneLinkCode(PhoneLinkCode(host: parts[0], port: port, key: key.lowercased()).text)
    }

    private static func key(_ service: String) throws -> String? {
        var found: CFTypeRef?
        let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: "key", kSecReturnData: true]
        let status = SecItemCopyMatching(query as CFDictionary, &found)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = found as? Data else { throw LinkStore.Failure(status: status) }
        return String(decoding: data, as: UTF8.self)
    }
}

/// What the person who starts the app from a Mac can ask for, without a tap on the iPhone.
struct LaunchRequest: Equatable {
    var freeTest: Int?
    var setFreeing: Bool?
    var sendLog = false
    var isEmpty: Bool { self == LaunchRequest() }

    /// Anything that is not whole and correct is left out.
    init(_ arguments: [String] = []) {
        func value(_ name: String) -> String? {
            guard let place = arguments.firstIndex(of: name), place + 1 < arguments.count else { return nil }
            return arguments[place + 1]
        }
        freeTest = value("--free-test").flatMap { Int($0) }.flatMap { FreeingTestPlan.allowed.contains($0) ? $0 : nil }
        setFreeing = switch value("--set-freeing") { case "on": true; case "off": false; default: nil }
        sendLog = arguments.contains("--send-log")
    }
}
