import Foundation
import PendantKit

/// The keys and tokens of the AI services, in the Keychain: readable after the first unlock, and only on this iPhone. They are
/// never shown again and never in the log.
struct AssistantKeys: Sendable {
    struct Name: RawRepresentable, Hashable, Sendable {
        var rawValue: String
        static let claude = Name(rawValue: "claude"), chatGPT = Name(rawValue: "chatGPT")
        /// Each server has its own, and gets only this one.
        static func server(_ id: UUID) -> Name { Name(rawValue: "server-\(id.uuidString)") }
    }
    var load: @Sendable (Name) throws -> Data?
    var save: @Sendable (Name, Data) throws -> Void
    var delete: @Sendable (Name) throws -> Void

    static let keychain = AssistantKeys(load: { try KeychainBox.load($0.rawValue) }, save: { try KeychainBox.save($1, $0.rawValue) }, delete: { try KeychainBox.delete($0.rawValue) })

    func has(_ provider: AssistantProvider) -> Bool { (try? load(provider == .claude ? .claude : .chatGPT)) != nil }

    /// Nil when it cannot be a key of Anthropic. A key of another company would go to the wrong place.
    static func claudeKey(_ text: String) -> Data? {
        let key = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return key.hasPrefix("sk-ant-") && key.count > 20 && key.allSatisfy { $0.isASCII && !$0.isWhitespace } ? Data(key.utf8) : nil
    }

    func account() throws -> ChatGPTAccount? { try load(.chatGPT).map { try JSONDecoder().decode(ChatGPTAccount.self, from: $0) } }
    func save(_ account: ChatGPTAccount) throws { try save(.chatGPT, JSONEncoder().encode(account)) }
}

private enum KeychainBox {
    private static func query(_ account: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "capital.sureka.pendant.phone.assistant", kSecAttrAccount: account]
    }

    static func save(_ data: Data, _ account: String) throws {
        let values: [CFString: Any] = [kSecValueData: data, kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        var status = SecItemUpdate(query(account) as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound { status = SecItemAdd(query(account).merging(values) { $1 } as CFDictionary, nil) }
        guard status == errSecSuccess else { throw LinkStore.Failure(status: status) }
    }

    static func load(_ account: String) throws -> Data? {
        var found: CFTypeRef?
        let status = SecItemCopyMatching(query(account).merging([kSecReturnData: true]) { $1 } as CFDictionary, &found)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = found as? Data else { throw LinkStore.Failure(status: status) }
        return data
    }

    static func delete(_ account: String) throws {
        let status = SecItemDelete(query(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw LinkStore.Failure(status: status) }
    }
}
