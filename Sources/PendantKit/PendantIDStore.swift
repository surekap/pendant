import Foundation

public enum PendantIDError: Error, Equatable, Sendable {
    case unreadableFile
    case severalPendants(Int)
    case unreadableDeletedPages
    case savedIDNotInLibrary(String)
}

extension PendantIDError: CustomStringConvertible {
    private static let whereTheIDsAre = "The IDs are the names of the folders in RawPageVault/raw-pages. "
        + "Nothing stored is lost, and nothing is erased from the Pendant."

    /// Shown to the person, also as the last error of a page that could not be stored.
    public var description: String {
        switch self {
        case .unreadableFile:
            "The file \(PendantIDStore.fileName) in the library folder could not be read."
        case .severalPendants(let count):
            "The pages in this library have \(count) different Pendant IDs, and the app does not guess which one to use. "
                + "Write the file \(PendantIDStore.fileName) in the library folder with the ID to use: "
                + #"{"version":1,"pendantID":"<ID>"}. "#
                + Self.whereTheIDsAre
        case .savedIDNotInLibrary(let id):
            "The ID in the file \(PendantIDStore.fileName) in the library folder is \(id), but no page in this library has that ID. "
                + "Correct the ID in the file. " + Self.whereTheIDsAre
        case .unreadableDeletedPages:
            "The list of deleted recordings, \(DeletedEncounterRegistry.fileName) in the library folder, could not be read. Open the app again."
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
        let data: Data?
        do { data = try Self.contents(of: file) } catch { throw PendantIDError.unreadableFile }
        guard let data else { return nil }
        guard let document = try? JSONDecoder().decode(Document.self, from: data), document.version == 1,
              PendantPageLedger.isSafeIdentifier(document.pendantID) else { throw PendantIDError.unreadableFile }
        return document.pendantID
    }

    /// The saved ID; else the one ID in the vault; else the one ID of the deleted pages, which must not come back under
    /// another name; else `connected`. Saves the result before it returns. A person can write the file, so a saved ID that no
    /// stored or deleted page has is taken for a mistake.
    public func resolve(vaultIDs: Set<String>, connected: String) throws -> String {
        if let saved = try saved() {
            guard try vaultIDs.isEmpty || vaultIDs.contains(saved) || deletedIDs().contains(saved) else {
                throw PendantIDError.savedIDNotInLibrary(saved)
            }
            return saved
        }
        var known = vaultIDs
        if known.isEmpty { known = try deletedIDs() }
        guard known.count <= 1 else { throw PendantIDError.severalPendants(known.count) }
        let id = known.first ?? connected
        // It could not be read back, and then every later sync would stop.
        guard PendantPageLedger.isSafeIdentifier(id) else { throw PendantPageLedgerError.unsafeIdentifier(id) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try encoder.encode(Document(version: 1, pendantID: id)).write(to: file, options: .atomic)
        return id
    }

    /// Only reads. `DeletedEncounterRegistry.init` would move a damaged list, and then the library could not report it.
    private func deletedIDs() throws -> Set<String> {
        do {
            guard let data = try Self.contents(of: folder.appendingPathComponent(DeletedEncounterRegistry.fileName)) else { return [] }
            return try DeletedEncounterRegistry.deviceIDs(in: data)
        } catch {
            throw PendantIDError.unreadableDeletedPages
        }
    }

    /// Nil only when there is no such file. Any other problem throws, so that it is never taken for "no file".
    private static func contents(of file: URL) throws -> Data? {
        do {
            return try Data(contentsOf: file)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        }
    }
}
