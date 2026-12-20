import Foundation
import PendantKit
import Security

/// The address of the receiver on the Mac. The connection is plain HTTP, which is safe only because Tailscale encrypts it.
/// So only a Tailscale address is accepted, the same range as in Info.plist. The simulator also accepts 127.0.0.1.
struct ReceiverAddress: Equatable {
    static let defaultPort = 8765
    #if targetEnvironment(simulator)
    static let loopback = true
    #else
    static let loopback = false
    #endif

    let host: String
    let port: Int
    var text: String { "\(host):\(port)" }

    init?(_ typed: String, allowsLoopback: Bool = ReceiverAddress.loopback) {
        var text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("http://") { text.removeFirst("http://".count) }
        if text.hasSuffix("/") { text.removeLast() }
        let parts = text.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard (1...2).contains(parts.count) else { return nil }
        let numbers = parts[0].split(separator: ".", omittingEmptySubsequences: false).map { Self.number(String($0), upTo: 255) }
        guard numbers.count == 4, let a = numbers[0], let b = numbers[1], let c = numbers[2], let d = numbers[3] else { return nil }
        let isTailscale = a == 100 && (64...127).contains(b)
        guard isTailscale || (allowsLoopback && [a, b, c, d] == [127, 0, 0, 1]) else { return nil }
        guard let port = parts.count == 2 ? Self.number(parts[1], upTo: 65_535) : Self.defaultPort, port > 0 else { return nil }
        (host, self.port) = (parts[0], port)
    }

    /// Only plain digits, without a zero in front.
    private static func number(_ text: String, upTo limit: Int) -> Int? {
        guard !text.isEmpty, text.count <= 5, text.utf8.allSatisfy({ (48...57).contains($0) }), text == "0" || text.first != "0",
              let value = Int(text), value <= limit else { return nil }
        return value
    }

    private func url(_ path: String) -> URL { URL(string: "http://\(text)\(path)")! }
    var hello: URL { url("/hello") }
    var log: URL { url("/log") }
    /// The sessions and runs of the Pendant are numbers, so the path needs no encoding.
    func page(_ page: PendantPageIdentity) -> URL { url("/pages/\(page.sessionID)/\(page.runID)/\(page.sequence)-\(page.pageIndex).raw") }
}

/// The key of the receiver, in the Keychain: readable after the first unlock, and only on this iPhone.
enum ReceiverKey {
    struct Failure: Error { let status: OSStatus }
    private static let service = "capital.sureka.pendant.phonetest.receiver"

    /// Nil when it cannot be a key: the receiver makes 64 hexadecimal digits.
    static func clean(_ typed: String) -> String? {
        let key = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        return key.range(of: "^[0-9a-fA-F]{64}$", options: .regularExpression) == nil ? nil : key
    }

    private static func query(_ account: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account]
    }

    static func save(_ key: String, account: String = "key") throws {
        let values: [CFString: Any] = [kSecValueData: Data(key.utf8), kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        var status = SecItemUpdate(query(account) as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound { status = SecItemAdd(query(account).merging(values) { $1 } as CFDictionary, nil) }
        guard status == errSecSuccess else { throw Failure(status: status) }
    }

    /// Nil only when there is no key.
    static func load(account: String = "key") throws -> String? {
        var found: CFTypeRef?
        let status = SecItemCopyMatching(query(account).merging([kSecReturnData: true]) { $1 } as CFDictionary, &found)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = found as? Data else { throw Failure(status: status) }
        return String(decoding: data, as: UTF8.self)
    }

    /// For the tests.
    static func delete(account: String) { SecItemDelete(query(account) as CFDictionary) }
    static func protection(account: String) -> String? {
        var found: CFTypeRef?
        SecItemCopyMatching(query(account).merging([kSecReturnAttributes: true]) { $1 } as CFDictionary, &found)
        return (found as? [CFString: Any])?[kSecAttrAccessible] as? String
    }
}
