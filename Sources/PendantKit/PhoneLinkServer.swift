import Domain
import Foundation
import Network

/// The small HTTP server for the iPhone. It listens on the Mac's Tailscale address only, and takes connections only from
/// Tailscale addresses. Each request needs the key. Tailscale encrypts the link.
public actor PhoneLinkServer {
    public enum State: Equatable, Sendable {
        case stopped
        /// Tailscale is off, or not installed.
        case waitingForAddress
        case listening(host: String, port: Int)
        /// Tried again at the next look.
        case failed
    }

    struct Limits: Sendable {
        var connections = 8
        var idle: TimeInterval = 30
        var addressCheck: TimeInterval = 30
        /// A body that is refused is still read up to this size, so that the answer reaches the iPhone and not a broken connection.
        var drain = 8 * 1024 * 1024
    }

    private let port: Int
    private let router: PhoneLinkRouter
    private let address: @Sendable () -> String?
    private let allowsPeer: @Sendable (String) -> Bool
    private let limits: Limits
    private let onState: @Sendable (State) -> Void
    private let queue = DispatchQueue(label: "\(AppIdentity.bundleIdentifier).phone-link")
    private var listener: (listener: NWListener, host: String)?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var watch: Task<Void, Never>?
    private(set) var state = State.stopped { didSet { if state != oldValue { onState(state) } } }

    public init(port: Int, key: String, handlers: PhoneLinkHandlers, onState: @escaping @Sendable (State) -> Void) {
        self.init(port: port, key: key, handlers: handlers, address: { TailscaleAddress.current() }, allowsPeer: { PhoneLinkCode.isTailscale($0) },
                  limits: Limits(), onState: onState)
    }

    init(port: Int, key: String, handlers: PhoneLinkHandlers, address: @escaping @Sendable () -> String?, allowsPeer: @escaping @Sendable (String) -> Bool,
         limits: Limits = Limits(), onState: @escaping @Sendable (State) -> Void = { _ in }) {
        self.port = port
        router = PhoneLinkRouter(key: key, handlers: handlers)
        self.address = address
        self.allowsPeer = allowsPeer
        self.limits = limits
        self.onState = onState
    }

    /// Looks for the address now and then, so that the server follows Tailscale when it starts, stops or gets another address.
    public func start() {
        guard watch == nil else { return }
        watch = Task { [limits] in
            while !Task.isCancelled {
                self.followAddress()
                try? await Task.sleep(for: .seconds(limits.addressCheck))
            }
        }
    }

    /// Ends at once, also for a request that is being read.
    public func stop() {
        watch?.cancel()
        watch = nil
        closeListener()
        state = .stopped
    }

    private func closeListener() {
        listener?.listener.cancel()
        listener = nil
        for connection in connections.values { connection.cancel() }
        connections = [:]
    }

    private func followAddress() {
        guard !Task.isCancelled else { return }
        guard let host = address() else {
            closeListener()
            state = .waitingForAddress
            return
        }
        if let listener, listener.host == host { return }
        closeListener()
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: UInt16(port)) ?? .any)
        guard let new = try? NWListener(using: parameters) else { state = .failed; return }
        new.newConnectionHandler = { [weak self] connection in
            Task { await self?.accept(connection, from: new) }
        }
        new.stateUpdateHandler = { [weak self] change in
            Task { await self?.listenerChanged(new, host: host, to: change) }
        }
        listener = (new, host)
        new.start(queue: queue)
    }

    private func listenerChanged(_ changed: NWListener, host: String, to change: NWListener.State) {
        guard listener?.listener === changed else { return }
        switch change {
        case .ready: state = .listening(host: host, port: Int(changed.port?.rawValue ?? UInt16(port)))
        case .failed, .waiting:
            closeListener() // the next look makes a new one
            state = .failed
        default: break
        }
    }

    private func accept(_ connection: NWConnection, from source: NWListener) {
        guard listener?.listener === source, connections.count < limits.connections, let peer = Self.address(of: connection.endpoint), allowsPeer(peer) else {
            connection.cancel()
            return
        }
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        connection.start(queue: queue)
        Task.detached { [router, limits] in
            await PhoneLinkConnection(connection: connection, idle: limits.idle, drain: limits.drain).serve(router)
            await self.ended(id)
        }
    }

    private func ended(_ id: ObjectIdentifier) { connections.removeValue(forKey: id)?.cancel() }

    var openConnections: Int { connections.count }

    private static func address(of endpoint: NWEndpoint) -> String? {
        guard case .hostPort(.ipv4(let address), _) = endpoint else { return nil }
        // An address can have the name of its interface after it.
        return "\(address)".split(separator: "%").first.map(String.init)
    }
}

/// One connection with one request.
private struct PhoneLinkConnection: Sendable {
    enum Problem: Error { case ended }

    let connection: NWConnection
    let idle: TimeInterval
    let drain: Int

    func serve(_ router: PhoneLinkRouter) async {
        guard let (data, rest) = try? await withLimit(idle, { try await readHead() }) else { return }
        guard let head = HTTPRequestHead(data) else { return await finish(.problem(400, "This is not a request.")) }
        if let refusal = router.refusal(head) {
            if let length = head.contentLength, length > rest.count, length <= drain, head.headers["expect"] == nil { try? await read(length - rest.count) { _ in } }
            return await finish(refusal)
        }
        var body = rest
        let length = head.contentLength ?? 0
        if length > body.count {
            if head.headers["expect"] != nil { try? await send(Data("HTTP/1.1 100 Continue\r\n\r\n".utf8)) }
            body.reserveCapacity(length)
            guard (try? await read(length - body.count, { body.append($0) })) != nil else { return }
        }
        await finish(router.answer(head, body: Data(body.prefix(length))))
    }

    private func readHead() async throws -> (Data, Data) {
        var data = Data()
        while true {
            if let end = data.range(of: Data("\r\n\r\n".utf8)) { return (Data(data[..<end.lowerBound]), Data(data[end.upperBound...])) }
            guard data.count <= HTTPRequestHead.maximumBytes else { throw Problem.ended }
            data.append(try await receive())
        }
    }

    private func read(_ count: Int, _ take: (Data) -> Void) async throws {
        var missing = count
        while missing > 0 {
            let data = try await withLimit(idle) { try await receive() }
            missing -= data.count
            take(data)
        }
    }

    private func finish(_ wanted: HTTPAnswer) async {
        var answer = wanted
        var file: FileHandle?
        var length = 0
        if case .file(let url) = answer.body {
            if let handle = try? FileHandle(forReadingFrom: url), let size = try? handle.seekToEnd(), (try? handle.seek(toOffset: 0)) != nil {
                (file, length) = (handle, Int(size))
            } else {
                answer = .problem(503, "The audio could not be read.")
            }
        }
        defer { try? file?.close() }
        if case .data(let data) = answer.body { length = data.count }
        var head = "HTTP/1.1 \(answer.status) \(HTTPAnswer.reason(answer.status))\r\nContent-Length: \(length)\r\nConnection: close\r\n"
        for (name, value) in answer.headers.sorted(by: { $0.key < $1.key }) { head += "\(name): \(value)\r\n" }
        do {
            var first = Data((head + "\r\n").utf8)
            if case .data(let data) = answer.body { first.append(data) }
            try await withLimit(idle * 4) { try await send(first) }
            while let chunk = try file?.read(upToCount: 64 * 1024), !chunk.isEmpty { try await withLimit(idle * 2) { try await send(chunk) } }
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .idempotent)
            // The other side closes when it has everything. Closing first could cut off the end of the answer.
            try await withLimit(idle) { while true { _ = try await receive() } }
        } catch {}
    }

    private func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { done.resume(throwing: error) } else { done.resume() }
            })
        }
    }

    /// At least one byte. Throws at the end.
    private func receive() async throws -> Data {
        try await withCheckedThrowingContinuation { done in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { data, _, _, error in
                if let data, !data.isEmpty { done.resume(returning: data) } else { done.resume(throwing: error ?? Problem.ended) }
            }
        }
    }

    /// Closes the connection when `work` takes too long. Everything that waits for it then ends with an error.
    private func withLimit<T>(_ seconds: TimeInterval, _ work: () async throws -> T) async throws -> T {
        let timer = Task { [connection] in
            try await Task.sleep(for: .seconds(seconds))
            connection.cancel()
        }
        defer { timer.cancel() }
        return try await work()
    }
}

/// The Mac's own address in the Tailscale network.
public enum TailscaleAddress {
    /// Only on a tunnel interface: some internet providers use the same range of addresses.
    public static func current() -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return nil }
        defer { freeifaddrs(list) }
        var next = list
        while let entry = next?.pointee {
            next = entry.ifa_next
            guard let address = entry.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                  entry.ifa_flags & UInt32(IFF_UP) != 0, String(cString: entry.ifa_name).hasPrefix("utun") else { continue }
            var text = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &text, socklen_t(text.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let host = String(decoding: text.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            if PhoneLinkCode.isTailscale(host) { return host }
        }
        return nil
    }
}
