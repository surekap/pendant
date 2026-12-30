import Crypto
import Domain
import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// The only unsealed request from the phone contains a fresh random challenge.
/// Bind the proof to that challenge and the address in the QR code. A background
/// task can run on another network hours later, so seal both messages too.
public struct DirectLink: Sendable {
    private let key: TransferKey
    private let base: URL

    public init(_ code: PhoneLinkCode) throws {
        guard PhoneLinkCode(code.text) == code, let url = URL(string: "http://\(code.host):\(code.port)") else {
            throw URLError(.badURL)
        }
        base = url
        let material = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: Data(code.key.utf8)),
            info: Data("Chinwaggle direct v2 \(code.host):\(code.port)".utf8), outputByteCount: 32)
        key = TransferKey(id: "direct-link-v002", secret: material.withUnsafeBytes { Data($0) }, madeAt: .distantPast)
    }

    func proof(challenge: UUID, ticket: UUID) throws -> Data {
        try CloudSeal.seal(Data(ticket.uuidString.utf8), with: key, box: .toPhone, name: "proof-\(challenge)")
    }

    private func outer(_ path: String, timeout: TimeInterval) -> URLRequest {
        var request = URLRequest(url: base.appendingPathComponent(path), cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpShouldHandleCookies = false
        return request
    }

    public func prepare(_ request: URLRequest, body: Data, session: URLSession) async throws -> (request: URLRequest, body: Data) {
        guard let url = request.url, url.path.hasPrefix("/v1/"), url == base.appendingPathComponent(url.path) else {
            throw URLError(.badURL)
        }
        let challenge = UUID()
        let check = outer("v2/proof/\(challenge)", timeout: min(request.timeoutInterval, 15))
        let (data, response) = try await session.data(for: check, delegate: NoRedirect())
        guard response.url == check.url, (response as? HTTPURLResponse)?.statusCode == 200,
            let proof = try? CloudSeal.open(data, keys: [key], box: .toPhone, name: "proof-\(challenge)"),
            let ticket = UUID(uuidString: String(decoding: proof, as: UTF8.self))
        else {
            throw URLError(.serverCertificateUntrusted)
        }
        var call = CloudCall(id: ticket, madeAt: Date(), method: request.httpMethod ?? "GET", target: url.path)
        for header in ["if-none-match", "x-sha256", "content-type"] {
            call.headers[header] = request.value(forHTTPHeaderField: header)
        }
        var upload = outer("v2/send/\(ticket)", timeout: request.timeoutInterval)
        upload.httpMethod = "POST"
        upload.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        return (upload, try CloudSeal.seal(CloudFrame.encode(call, body), with: key, box: .toMac, name: "request-\(ticket)"))
    }

    func decodeRequest(ticket: UUID, data: Data) throws -> (CloudCall, Data) {
        let plain = try CloudSeal.open(data, keys: [key], box: .toMac, name: "request-\(ticket)")
        let (call, content) = try CloudFrame.decode(CloudCall.self, plain)
        guard call.id == ticket else { throw CloudSealError.damaged }
        return (call, content)
    }

    func sealReply(ticket: UUID, status: Int, headers: [String: String], body: Data) throws -> Data {
        let reply = CloudReply(call: ticket, madeAt: Date(), status: status, headers: headers)
        return try CloudSeal.seal(CloudFrame.encode(reply, body), with: key, box: .toPhone, name: "reply-\(ticket)")
    }

    public func response(original: URLRequest, data: Data, response: URLResponse) throws -> (Data, HTTPURLResponse) {
        guard let url = original.url, let ticket = UUID(uuidString: url.lastPathComponent),
            url == base.appendingPathComponent("v2/send/\(ticket)"), response.url == url,
            (response as? HTTPURLResponse)?.statusCode == 200
        else { throw URLError(.badServerResponse) }
        let plain = try CloudSeal.open(data, keys: [key], box: .toPhone, name: "reply-\(ticket)")
        let (reply, content) = try CloudFrame.decode(CloudReply.self, plain)
        guard reply.call == ticket,
            let answer = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers)
        else {
            throw CloudSealError.damaged
        }
        return (content, answer)
    }

    public func exchange(_ request: URLRequest, body: Data, session: URLSession) async throws -> (Data, HTTPURLResponse) {
        let upload = try await prepare(request, body: body, session: session)
        let (bytes, reply) = try await session.upload(for: upload.request, from: upload.body, delegate: NoRedirect())
        return try response(original: upload.request, data: bytes, response: reply)
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }
}
