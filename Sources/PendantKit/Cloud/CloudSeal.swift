import Crypto
import Foundation

/// The key of the messages in iCloud. Only the Mac makes one: two devices that make a key at the same time would not
/// understand each other. `id` is not secret, because the seal names its key with it.
public struct TransferKey: Codable, Equatable, Sendable {
    public var id: String
    public var secret: Data
    public var madeAt: Date
    /// The Mac that made it. Only this Mac answers messages with this key, so that two Macs never share the recordings.
    public var mac: String?

    public init(id: String, secret: Data, madeAt: Date, mac: String? = nil) { (self.id, self.secret, self.madeAt, self.mac) = (id, secret, madeAt, mac) }

    public static func new(at now: Date = Date(), mac: String? = nil) -> TransferKey {
        let secret = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        let id = SymmetricKey(size: .init(bitCount: 64)).withUnsafeBytes { $0.map { String(format: "%02x", $0) }.joined() }
        return TransferKey(id: id, secret: secret, madeAt: now, mac: mac)
    }
}

/// The keys that both devices have. The real ones are in iCloud Keychain.
public protocol CloudKeys: Sendable {
    func keys() throws -> [TransferKey]
    func add(_ key: TransferKey) throws
}

public extension CloudKeys {
    func newest() throws -> TransferKey? { try keys().max { ($0.madeAt, $0.id) < ($1.madeAt, $1.id) } }
}

/// Where a message goes. Each is a zone of its own, so that no device gets its own messages back.
public enum CloudBox: String, Codable, CaseIterable, Sendable {
    case toMac = "ToMac", toPhone = "ToPhone"
}

public enum CloudSealError: Error, Equatable, Sendable {
    /// The key can still be on its way through iCloud Keychain.
    case unknownKey
    /// Other bytes, or a message that was put under another name or into another box.
    case damaged
}

/// `CWI1`, the ID of the key (16 characters), and then AES-GCM (nonce, text, tag). The box, the name and the ID of the key
/// are part of the seal, so that nobody can give the answer to one question to another one.
public enum CloudSeal {
    static let magic = Data("CWI1".utf8)
    static let idLength = 16

    private static func bound(_ box: CloudBox, _ name: String, _ key: String) -> Data { magic + Data("\(key)|\(box.rawValue)|\(name)".utf8) }

    public static func seal(_ data: Data, with key: TransferKey, box: CloudBox, name: String) throws -> Data {
        guard key.id.utf8.count == idLength, key.secret.count == 32 else { throw CloudSealError.damaged }
        let sealed = try AES.GCM.seal(data, using: SymmetricKey(data: key.secret), authenticating: bound(box, name, key.id))
        guard let combined = sealed.combined else { throw CloudSealError.damaged }
        return magic + Data(key.id.utf8) + combined
    }

    static func keyID(_ sealed: Data) -> String? { String(data: sealed.dropFirst(magic.count).prefix(idLength), encoding: .utf8) }

    public static func open(_ data: Data, keys: [TransferKey], box: CloudBox, name: String) throws -> Data {
        let rest = data.dropFirst(magic.count)
        guard data.starts(with: magic), rest.count > idLength, let id = String(data: rest.prefix(idLength), encoding: .utf8) else { throw CloudSealError.damaged }
        guard let key = keys.first(where: { $0.id == id }) else { throw CloudSealError.unknownKey }
        do {
            return try AES.GCM.open(AES.GCM.SealedBox(combined: Data(rest.dropFirst(idLength))), using: SymmetricKey(data: key.secret),
                                    authenticating: bound(box, name, id))
        } catch { throw CloudSealError.damaged }
    }
}
