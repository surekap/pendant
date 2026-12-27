import Foundation

/// Another app that the owner allowed.
public struct GatewayClient: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let name: String
    public internal(set) var scopes: Set<GatewayScope>
    public let createdAt: Date
    public internal(set) var lastContact: Date?
    /// SHA-256 of the token. The token itself is never saved.
    let tokenHash: String
}

/// An app asks for access, and the owner decides.
public struct GatewayRequest: Equatable, Identifiable, Sendable {
    /// A secret between the app and the Mac: with it the app gets its token.
    public let id: String
    public let name: String
    /// What the app wants. `items` is always in it.
    public let scopes: Set<GatewayScope>
    /// The app and the Mac show the same one.
    public let code: String
    public let expiresAt: Date
    /// A client that wants more scopes. Nil for a new one.
    public let client: UUID?

    /// What is selected when the sheet opens: notes and audio only when the app has them already.
    public func preselected(_ apps: [GatewayClient]) -> Set<GatewayScope> {
        let has = apps.first { $0.id == client }?.scopes ?? []
        return scopes.subtracting(Set([.notes, .media]).subtracting(has)).union([.items])
    }
}

/// The apps that can read the library, in `gateway-clients.json`. When that file cannot be read, no app has access, and
/// the file is never replaced by itself.
public final class GatewayClients: @unchecked Sendable {
    public enum Problem: Error, Equatable { case damaged, anotherWaits, noName, wrongToken }

    enum Answer: Equatable {
        case waiting, denied
        /// The token is there one time, and only for a new client.
        case allowed(GatewayClient, token: String?)
        /// Never asked, too late, or answered already.
        case unknown
    }

    public static let fileName = "gateway-clients.json"
    static let requestTime: TimeInterval = 600

    private struct File: Codable {
        var version = 1
        var libraryID = UUID()
        var clients: [GatewayClient] = []
    }

    private enum Decision { case none, denied, allowed(Set<GatewayScope>) }

    private let url: URL
    private let lock = NSLock()
    private var file = File()
    private var damaged = false
    private var savedContacts: [UUID: Date] = [:]
    private var requests: [String: (request: GatewayRequest, decision: Decision)] = [:]

    public init(root: URL) {
        url = root.appendingPathComponent(Self.fileName)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do { file = try JSONDecoder().decode(File.self, from: Data(contentsOf: url)) } catch { damaged = true }
    }

    public var isDamaged: Bool { lock.withLock { damaged } }
    public var all: [GatewayClient] { lock.withLock { file.clients } }
    var libraryID: UUID { lock.withLock { file.libraryID } }

    public func client(_ id: UUID) -> GatewayClient? { lock.withLock { file.clients.first { $0.id == id } } }

    func client(token: String) -> GatewayClient? {
        let hash = Self.hash(token)
        return lock.withLock { file.clients.first { $0.tokenHash == hash } }
    }

    /// The token is shown one time.
    public func add(name: String, scopes: Set<GatewayScope>, now: Date = Date()) throws -> (GatewayClient, token: String) {
        try lock.withLock { try add(name, scopes, now) }
    }

    private func add(_ name: String, _ scopes: Set<GatewayScope>, _ now: Date) throws -> (GatewayClient, token: String) {
        let name = Self.clean(name)
        guard !name.isEmpty else { throw Problem.noName }
        let token = Self.secret()
        let client = GatewayClient(id: UUID(), name: name, scopes: scopes.union([.items]), createdAt: now, tokenHash: Self.hash(token))
        try change { $0.clients.append(client) }
        return (client, token)
    }

    /// Its access stops at once.
    public func remove(_ id: UUID) throws { try lock.withLock { try change { $0.clients.removeAll { $0.id == id } } } }

    public func take(_ scope: GatewayScope, from id: UUID) throws {
        guard scope != .items else { return }
        try lock.withLock { try change { file in for index in file.clients.indices where file.clients[index].id == id { file.clients[index].scopes.remove(scope) } } }
    }

    /// Saved at most one time in a minute.
    func contact(_ id: UUID, now: Date = Date()) {
        lock.withLock {
            guard let index = file.clients.firstIndex(where: { $0.id == id }) else { return }
            file.clients[index].lastContact = now
            guard abs(now.timeIntervalSince(savedContacts[id] ?? .distantPast)) >= 60 else { return }
            savedContacts[id] = now
            try? change { _ in }
        }
    }

    /// Only one request waits at a time. `token`: a client that wants more scopes. The same app can ask again, because it does
    /// not know its old request after it started again.
    func ask(name: String, scopes: Set<GatewayScope>, token: String? = nil, now: Date = Date()) throws -> GatewayRequest {
        let old = token.map { client(token: $0) }
        if let old, old == nil { throw Problem.wrongToken }
        let name = old??.name ?? Self.clean(name)
        guard !name.isEmpty else { throw Problem.noName }
        return try lock.withLock {
            guard !damaged else { throw Problem.damaged }
            if let waiting = waiting(now) {
                guard waiting.name == name, waiting.client == old??.id else { throw Problem.anotherWaits }
                requests[waiting.id] = nil
            }
            let request = GatewayRequest(id: Self.secret(), name: name, scopes: scopes.union([.items]), code: String(format: "%06d", Int.random(in: 0..<1_000_000)),
                                         expiresAt: now.addingTimeInterval(Self.requestTime), client: old??.id)
            requests[request.id] = (request, .none)
            return request
        }
    }

    public func pending(now: Date = Date()) -> GatewayRequest? { lock.withLock { waiting(now) } }

    private func waiting(_ now: Date) -> GatewayRequest? {
        requests = requests.filter { $0.value.request.expiresAt > now }
        return requests.values.first { if case .none = $0.decision { true } else { false } }?.request
    }

    /// `allow` nil: the owner does not allow it. False when the request does not wait any more.
    public func decide(_ id: String, allow: Set<GatewayScope>?, now: Date = Date()) -> Bool {
        lock.withLock {
            guard let request = waiting(now), request.id == id else { return false }
            requests[id]?.decision = allow.map { .allowed($0.intersection(request.scopes)) } ?? .denied
            return true
        }
    }

    /// The client is made here and not at the decision, so its token is never anywhere but in this answer.
    func answer(_ id: String, now: Date = Date()) throws -> Answer {
        try lock.withLock {
            guard let (request, decision) = requests[id], request.expiresAt > now else { return .unknown }
            switch decision {
            case .none: return .waiting
            case .denied: return .denied
            case .allowed(let allowed):
                guard let client = request.client else {
                    let made = try add(request.name, allowed, now)
                    requests[id] = nil
                    return .allowed(made.0, token: made.token)
                }
                try change { file in
                    guard let index = file.clients.firstIndex(where: { $0.id == client }) else { return }
                    // What it did not ask for stays as it is.
                    file.clients[index].scopes = file.clients[index].scopes.subtracting(request.scopes).union(allowed).union([.items])
                }
                requests[id] = nil
                return file.clients.first { $0.id == client }.map { .allowed($0, token: nil) } ?? .unknown
            }
        }
    }

    /// The owner gives up a damaged file. It stays under another name. All apps must ask again.
    public func startAgain(now: Date = Date()) throws {
        try lock.withLock {
            guard damaged else { return }
            try FileManager.default.moveItem(at: url, to: url.deletingLastPathComponent().appendingPathComponent("gateway-clients.damaged-\(Int(now.timeIntervalSince1970 * 1_000)).json"))
            (damaged, file) = (false, File())
        }
    }

    private func change(_ body: (inout File) -> Void) throws {
        guard !damaged else { throw Problem.damaged }
        var new = file
        body(&new)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try SecretFile.write(encoder.encode(new), to: url)
        file = new
    }

    /// 32 random bytes.
    private static func secret() -> String { (0..<32).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined() }
    private static func hash(_ token: String) -> String { PendantPageLedger.sha256Hex(Data(token.utf8)) }

    /// The owner sees this name when they decide. Characters that do not show, or that turn the text around, are left out.
    static func clean(_ name: String) -> String {
        let shown = name.unicodeScalars.map { scalar -> Character in
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator, .spaceSeparator, .format, .privateUse, .unassigned, .surrogate: " "
            default: Character(scalar)
            }
        }
        return String(String(shown).split(separator: " ").joined(separator: " ").prefix(60))
    }
}
