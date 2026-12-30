import Domain
import Foundation
import os

/// The existing router still owns validation and dispatch, including for iCloud.
/// Only this wrapper is exposed on the direct phone socket.
final class DirectLinkRouter: HTTPRouter {
    private let inner: PhoneLinkRouter
    private let address: @Sendable () -> String?
    private let port: @Sendable () -> Int
    private let tickets = OSAllocatedUnfairLock(initialState: [UUID: ContinuousClock.Instant]())

    init(key: String, handlers: PhoneLinkHandlers, address: @escaping @Sendable () -> String?, port: @escaping @Sendable () -> Int) {
        inner = PhoneLinkRouter(key: key, handlers: handlers)
        self.address = address
        self.port = port
    }

    /// Restarting the server invalidates outstanding tickets. The phone retries
    /// from its durable queue, just as it does after losing an acknowledgement.
    private func issue() -> UUID {
        tickets.withLock { issued in
            if issued.count >= 256, let oldest = issued.min(by: { $0.value < $1.value }) { issued[oldest.key] = nil }
            let id = UUID()
            issued[id] = .now
            return id
        }
    }

    private func valid(_ id: UUID, consume: Bool) -> Bool {
        tickets.withLock { issued in
            guard let start = issued[id] else { return false }
            if consume { issued[id] = nil }
            return start.duration(to: .now) < .seconds(86_400)
        }
    }

    private func id(_ head: HTTPRequestHead) -> UUID? {
        let prefix = head.method == "GET" ? "/v2/proof/" : "/v2/send/"
        guard head.target.hasPrefix(prefix) else { return nil }
        return UUID(uuidString: String(head.target.dropFirst(prefix.count)))
    }

    func problem(_ status: Int, _ text: String) -> HTTPAnswer { .problem(status, text) }

    func refusal(_ head: HTTPRequestHead) -> HTTPAnswer? {
        if head.method == "GET", head.target == "/v2/health" || id(head) != nil, head.contentLength ?? 0 == 0 { return nil }
        if head.method == "POST", let ticket = id(head), let bytes = head.contentLength,
            (1...(PhoneLink.maximumBodyBytes + HTTPRequestHead.maximumBytes)).contains(bytes)
        {
            // Only a peer that opened a proof gets a place for a large body.
            return valid(ticket, consume: false) ? nil : .problem(401, "Unknown or expired ticket.")
        }
        // An iPhone app from before the sealed link. It takes 400 as "these pages are bad" and sets them aside for hours.
        // After 503 it keeps them all and tries again.
        if head.target.hasPrefix("/v1/") { return .problem(503, "Update the iPhone app.") }
        return .problem(400, "Expected a sealed phone request.")
    }

    func answer(_ head: HTTPRequestHead, body: Data) async -> HTTPAnswer {
        guard let host = address() else { return .problem(503, "Link unavailable.") }
        if head.target == "/v2/health" { return HTTPAnswer(status: 200) }
        let denied = HTTPAnswer.problem(401, "Cannot verify this request.")
        guard let id = id(head) else { return denied }
        do {
            let link = try DirectLink(PhoneLinkCode(host: host, port: port(), key: inner.key))
            if head.method == "GET" {
                return HTTPAnswer(status: 200, body: .data(try link.proof(challenge: id, ticket: issue())))
            }
            let (call, data) = try link.decodeRequest(ticket: id, data: body)
            guard valid(id, consume: true) else { return denied }
            var request = HTTPRequestHead(method: call.method, target: call.target, headers: call.headers)
            request.headers["authorization"] = "Bearer \(inner.key)"
            request.headers["content-length"] = String(data.count)
            let answer: HTTPAnswer
            if let refusal = inner.refusal(request) { answer = refusal } else { answer = await inner.answer(request, body: data) }
            let bytes: Data
            switch answer.body {
            case .data(let content): bytes = content
            case .file(let url): bytes = try Data(contentsOf: url, options: .mappedIfSafe)
            }
            let reply = try link.sealReply(ticket: id, status: answer.status, headers: answer.headers, body: bytes)
            return HTTPAnswer(status: 200, body: .data(reply))
        } catch {
            return denied
        }
    }
}
