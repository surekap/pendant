#if canImport(Security)
import Foundation
import Security

/// The keys in iCloud Keychain. Both apps need the same access group.
public struct CloudKeychain: CloudKeys {
    static let service = "Chinwaggle iCloud link"
    private let group: String

    public init(group: String) { self.group = group }

    private var base: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: Self.service, kSecAttrAccessGroup: group,
         kSecAttrSynchronizable: true, kSecUseDataProtectionKeychain: true]
    }

    private func check(_ status: OSStatus) throws {
        if status != errSecSuccess { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }

    public func keys() throws -> [TransferKey] {
        var found: CFTypeRef?
        let status = SecItemCopyMatching(base.merging([kSecMatchLimit: kSecMatchLimitAll, kSecReturnData: true]) { $1 } as CFDictionary, &found)
        if status == errSecItemNotFound { return [] }
        try check(status)
        return (found as? [Data] ?? []).compactMap { try? JSONDecoder().decode(TransferKey.self, from: $0) }
    }

    public func add(_ key: TransferKey) throws {
        // Readable while the iPhone is locked, after the first unlock.
        try check(SecItemAdd(base.merging([kSecAttrAccount: key.id, kSecValueData: try JSONEncoder().encode(key),
                                           kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlock]) { $1 } as CFDictionary, nil))
    }

    /// Deletes the keys on all devices of the Apple Account.
    public func removeAll() throws {
        let status = SecItemDelete(base as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
    }
}

/// Which iCloud this build may use. A build from the source without a paid Apple membership has none, and shows only
/// Tailscale: `CKContainer` ends an app that has no right to use it.
public struct CloudRights: Equatable, Sendable {
    public var container: String
    public var keychainGroup: String

    /// The build scripts write both only together with the rights in the signature.
    public init?(info: [String: Any]) {
        guard let container = info["PendantCloudContainer"] as? String, container.hasPrefix("iCloud."),
              let group = info["PendantCloudKeychainGroup"] as? String, group.contains(".") else { return nil }
        (self.container, keychainGroup) = (container, group)
    }

    public static let ofThisApp: CloudRights? = {
        guard let rights = CloudRights(info: Bundle.main.infoDictionary ?? [:]) else { return nil }
        #if os(macOS)
        // The signature itself, because an app can be signed again without them.
        guard let task = SecTaskCreateFromSelf(nil),
              let containers = SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-container-identifiers" as CFString, nil) as? [String],
              containers.contains(rights.container) else { return nil }
        #endif
        return rights
    }()
}
#endif
