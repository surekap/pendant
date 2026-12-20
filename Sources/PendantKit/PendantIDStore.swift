import Foundation

public enum PendantIDError: Error, Equatable, Sendable {
    case unreadableFile
    case severalPendants(Int)
}

extension PendantIDError: CustomStringConvertible {
    /// Shown to the person, also as the last error of a page that could not be stored.
    public var description: String {
        switch self {
        case .unreadableFile:
            "The file \(PendantIDStore.fileName) in the library folder could not be read."
        case .severalPendants(let count):
            "The stored pages have \(count) different Pendant IDs, and the app does not guess which one to use."
        }
    }
}

/// The one ID in the names of all stored pages. Core Bluetooth's own ID is different on each device and can change after
/// a new pairing, and a page with another name is stored again. So the first ID is kept in a file and used from then on.
public struct PendantIDStore: Sendable {
    public static let fileName = "pendant-id.json"

    private struct Document: Codable {
        let version: Int
        let pendantID: String
    }

    private let folder: URL
    private var file: URL { folder.appendingPathComponent(Self.fileName) }

    public init(folder: URL) { self.folder = folder }

    /// Nil only when the file does not exist.
    public func saved() throws -> String? {
        let data: Data
        do {
            data = try Data(contentsOf: file)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        } catch {
            throw PendantIDError.unreadableFile
        }
        guard let document = try? JSONDecoder().decode(Document.self, from: data), document.version == 1,
              PendantPageLedger.isSafeIdentifier(document.pendantID) else { throw PendantIDError.unreadableFile }
        return document.pendantID
    }

    /// The saved ID; else the one ID in the vault; else `connected`. Saves the result before it returns.
    public func resolve(vaultIDs: Set<String>, connected: String) throws -> String {
        if let saved = try saved() { return saved }
        guard vaultIDs.count <= 1 else { throw PendantIDError.severalPendants(vaultIDs.count) }
        let id = vaultIDs.first ?? connected
        // It could not be read back, and then every later sync would stop.
        guard PendantPageLedger.isSafeIdentifier(id) else { throw PendantPageLedgerError.unsafeIdentifier(id) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try encoder.encode(Document(version: 1, pendantID: id)).write(to: file, options: .atomic)
        return id
    }
}
