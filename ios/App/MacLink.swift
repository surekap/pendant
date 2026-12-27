import Domain
import Foundation
import PendantKit
import Security

/// The addresses on the Mac. The connection is plain HTTP, which is safe only because Tailscale encrypts it. So the link
/// code accepts only a Tailscale address, the same range as in Info.plist.
extension PhoneLinkCode {
    private func url(_ path: String) -> URL { URL(string: "http://\(host):\(port)/v1/\(path)")! }
    var hello: URL { url("hello") }
    var log: URL { url("log") }
    var pages: URL { url("pages") }
    var library: URL { url("library") }
    var changes: URL { url("changes") }
    var live: URL { url("live") }
    func audio(_ recording: UUID) -> URL { url("audio/\(recording.uuidString)") }

    func request(_ url: URL, _ method: String = "GET") -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = method
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        return request
    }
}

/// The link with the Mac, in the Keychain: readable after the first unlock, and only on this iPhone.
enum LinkStore {
    struct Failure: Error { let status: OSStatus }
    private static let service = "capital.sureka.pendant.phone.link"

    private static func query(_ account: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account]
    }

    static func save(_ link: PhoneLinkCode, account: String = "mac") throws {
        let values: [CFString: Any] = [kSecValueData: Data(link.text.utf8), kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        var status = SecItemUpdate(query(account) as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound { status = SecItemAdd(query(account).merging(values) { $1 } as CFDictionary, nil) }
        guard status == errSecSuccess else { throw Failure(status: status) }
    }

    /// Nil only when there is no link.
    static func load(account: String = "mac") throws -> PhoneLinkCode? {
        var found: CFTypeRef?
        let status = SecItemCopyMatching(query(account).merging([kSecReturnData: true]) { $1 } as CFDictionary, &found)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = found as? Data, let link = PhoneLinkCode(String(decoding: data, as: UTF8.self)) else { throw Failure(status: status) }
        return link
    }

    /// For the tests.
    static func delete(account: String) { SecItemDelete(query(account) as CFDictionary) }
    static func protection(account: String) -> String? {
        var found: CFTypeRef?
        SecItemCopyMatching(query(account).merging([kSecReturnAttributes: true]) { $1 } as CFDictionary, &found)
        return (found as? [CFString: Any])?[kSecAttrAccessible] as? String
    }
}

enum MacError: Error, Equatable {
    case wrongKey
    /// The text is for the log and has no address.
    case problem(String)

    /// For the screen.
    var text: String {
        switch self {
        case .wrongKey: "The Mac does not accept the key."
        case .problem("http-503"): "The Mac cannot read its library now."
        case .problem(let kind) where kind.hasPrefix("other-version"): "The Pendant app on the Mac has another version than this app."
        case .problem: "The Mac does not answer. Is Tailscale on, and is the Mac awake?"
        }
    }
}

/// Short questions to the Mac while the app runs. The pages go with `Uploader`.
struct MacClient: Sendable {
    let link: PhoneLinkCode
    private let session: URLSession
    private static let shared: URLSession = {
        let settings = URLSessionConfiguration.ephemeral
        settings.timeoutIntervalForRequest = 20
        settings.urlCache = nil
        return URLSession(configuration: settings)
    }()

    init(_ link: PhoneLinkCode, session: URLSession? = nil) { (self.link, self.session) = (link, session ?? Self.shared) }

    private func ask(_ request: URLRequest, body: Data? = nil) async throws -> (Data, HTTPURLResponse) {
        let data: Data, response: URLResponse
        do {
            (data, response) = if let body { try await session.upload(for: request, from: body) } else { try await session.data(for: request) }
        } catch {
            throw MacError.problem(ErrorKind.name(error))
        }
        return (data, try Self.checked(response))
    }

    private static func checked(_ response: URLResponse) throws -> HTTPURLResponse {
        guard let answer = response as? HTTPURLResponse else { throw MacError.problem("no-http") }
        switch answer.statusCode {
        case 200, 304: return answer
        case 401: throw MacError.wrongKey
        default: throw MacError.problem("http-\(answer.statusCode)")
        }
    }

    private static func decode<Answer: Decodable>(_ type: Answer.Type, _ data: Data) throws -> Answer {
        do { return try PhoneLink.decoder.decode(type, from: data) } catch { throw MacError.problem("answer-not-readable") }
    }

    func hello() async throws -> HelloAnswer {
        let answer = try Self.decode(HelloAnswer.self, await ask(link.request(link.hello)).0)
        guard answer.version == PhoneLink.version else { throw MacError.problem("other-version-\(answer.version)") }
        return answer
    }

    /// Nil when the list is still the one of `revision`. The data is what came, to save it as it is.
    func library(revision: String?) async throws -> (LibrarySnapshot, Data)? {
        var request = link.request(link.library)
        if let revision { request.setValue(revision, forHTTPHeaderField: "If-None-Match") }
        let (data, answer) = try await ask(request)
        if answer.statusCode == 304 {
            guard revision != nil else { throw MacError.problem("http-304") }
            return nil
        }
        return try await Task.detached { (try Self.decode(LibrarySnapshot.self, data), data) }.value
    }

    /// One request at a time, and a short wait: the next one brings what this one could not.
    func live(_ body: LiveRequest) async -> LiveSender.Reply {
        var request = link.request(link.live, "POST")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 5
        do {
            let data = try await ask(request, body: PhoneLink.encoder.encode(body)).0
            return .taken(try Self.decode(LiveAnswer.self, data))
        } catch MacError.problem("http-404") {
            return .notFound
        } catch MacError.wrongKey {
            return .wrongKey
        } catch {
            return .failed
        }
    }

    func send(_ changes: [PhoneChange]) async throws -> [ChangeAnswer] {
        var request = link.request(link.changes, "POST")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 60
        let (data, _) = try await ask(request, body: try PhoneLink.encoder.encode(changes))
        return try Self.decode([ChangeAnswer].self, data)
    }

    /// A temporary file. Nil when the Mac has no audio for this recording. The Mac can need minutes to prepare a long one.
    func audio(_ recording: UUID) async throws -> URL? {
        var request = link.request(link.audio(recording))
        request.timeoutInterval = 600
        let file: URL, response: URLResponse
        do {
            (file, response) = try await session.download(for: request)
        } catch {
            throw MacError.problem(ErrorKind.name(error))
        }
        var isGood = false
        defer { if !isGood { try? FileManager.default.removeItem(at: file) } }
        if (response as? HTTPURLResponse)?.statusCode == 404 { return nil }
        let answer = try Self.checked(response)
        let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize
        guard answer.expectedContentLength < 0 || Int64(size ?? -1) == answer.expectedContentLength else { throw MacError.problem("audio-cut-off") }
        isGood = true
        return file
    }
}
