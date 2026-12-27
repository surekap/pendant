import Domain
import Foundation

/// The small HTTP server for the iPhone. It listens on the Mac's Tailscale address only, and takes connections only from
/// Tailscale addresses. Each request needs the key. Tailscale encrypts the link. The gateway for other apps is a second one of
/// these, with its own router and address (`GatewayServer.swift`).
public actor PhoneLinkServer {
    public enum State: Equatable, Sendable {
        case stopped
        /// Tailscale is off, or not installed.
        case waitingForAddress
        case listening(host: String, port: Int)
        /// Why, in words for a person. Tried again at the next look.
        case failed(String)
    }

    struct Limits: Sendable {
        /// Places for requests with the right key. As many connections can wait for their first lines at the same time.
        var connections = 8
        /// For all of the first lines, with the key. Short, because anybody in the Tailscale network can connect.
        var head: TimeInterval = 10
        /// For the next part of a body.
        var idle: TimeInterval = 30
        /// For the work of the app. Making the small audio copy of a long recording takes a while.
        var work: TimeInterval = 300
        var addressCheck: TimeInterval = 30
        /// How long the server may take to answer itself.
        var selfCheck: TimeInterval = 5
        /// A body that is refused is still read up to this size, so that the answer reaches the iPhone and not a broken connection.
        var drain = 8 * 1024 * 1024
    }

    private struct Open { let socket: PhoneSocket, number: Int; var hasPlace = false }

    private let port: Int
    private let router: any HTTPRouter
    private let address: @Sendable () -> String?
    private let allowsPeer: @Sendable (String) -> Bool
    private let limits: Limits
    private let onState: @Sendable (State) -> Void
    private let answers: @Sendable (_ host: String, _ port: Int) async -> Bool
    private var listener: (listener: PhoneListener, host: String)?
    private var connections: [ObjectIdentifier: Open] = [:]
    private var lastNumber = 0
    private var watch: Task<Void, Never>?
    private var pause: Task<Void, Never>?
    private var isStopped = false
    private var wantsNewListener = false
    private var failedChecks = 0
    private var wasUsed = false
    /// How many listeners were made. For the tests.
    private(set) var listenersMade = 0
    private(set) var state = State.stopped { didSet { if state != oldValue { onState(state) } } }

    public init(port: Int, key: String, handlers: PhoneLinkHandlers, onState: @escaping @Sendable (State) -> Void) {
        self.init(port: port, key: key, handlers: handlers, address: { TailscaleAddress.current() }, allowsPeer: { PhoneLinkCode.isTailscale($0) },
                  limits: Limits(), onState: onState)
    }

    init(port: Int, key: String, handlers: PhoneLinkHandlers, address: @escaping @Sendable () -> String?, allowsPeer: @escaping @Sendable (String) -> Bool,
         limits: Limits = Limits(), answers: (@Sendable (String, Int) async -> Bool)? = nil, onState: @escaping @Sendable (State) -> Void = { _ in }) {
        self.init(port: port, router: PhoneLinkRouter(key: key, handlers: handlers), address: address, allowsPeer: allowsPeer, limits: limits,
                  answers: answers ?? { host, port in await PhoneLinkConnection.selfCheck(host: host, port: port, key: key, limit: limits.selfCheck) }, onState: onState)
    }

    init(port: Int, router: any HTTPRouter, address: @escaping @Sendable () -> String?, allowsPeer: @escaping @Sendable (String) -> Bool, limits: Limits,
         answers: @escaping @Sendable (String, Int) async -> Bool, onState: @escaping @Sendable (State) -> Void) {
        self.port = port
        self.router = router
        self.address = address
        self.allowsPeer = allowsPeer
        self.limits = limits
        self.onState = onState
        self.answers = answers
    }

    /// Looks for the address now and then, so that the server follows Tailscale when it starts, stops or gets another address.
    /// Each look also makes sure that the server still answers: a listener can stop taking connections without any error.
    /// A server that was stopped does not start again, also when the two calls come in the wrong order.
    public func start() {
        guard watch == nil, !isStopped else { return }
        // Only this task makes and closes listeners.
        watch = Task {
            while !isStopped {
                if wantsNewListener { wantsNewListener = false; await closeListener() }
                await checkListener()
                await followAddress()
                if isStopped || wantsNewListener { continue }
                let pause = Task { [limits] in _ = try? await Task.sleep(for: .seconds(limits.addressCheck)) }
                self.pause = pause
                await pause.value
            }
            await closeListener()
        }
    }

    /// Ends at once, also for a request that is being read. Returns when the port is free.
    public func stop() async {
        isStopped = true
        watch?.cancel() // ends a check that is running
        pause?.cancel()
        closeConnections()
        await watch?.value
        state = .stopped
    }

    /// For a wake from sleep: the old listener can be dead without knowing it.
    public func renew() {
        wantsNewListener = true
        pause?.cancel()
    }

    /// After two failures in a row the listener is closed, so that `followAddress` makes a new one.
    private func checkListener() async {
        guard !isStopped, let listener else { return }
        // An open connection, or one since the last look, shows enough. A new listener would cut off an upload.
        if wasUsed || !connections.isEmpty { (wasUsed, failedChecks) = (false, 0); return }
        let works = await answers(listener.host, listener.listener.port)
        guard !isStopped, self.listener?.listener === listener.listener else { return }
        wasUsed = false
        failedChecks = works ? 0 : failedChecks + 1
        guard failedChecks >= 2, connections.isEmpty else { return }
        await closeListener()
        if !isStopped { state = .failed("The Mac does not answer at its own Tailscale address") }
    }

    private func closeConnections() {
        for open in connections.values { open.socket.cancel() } // each one closes itself then
    }

    private func closeListener() async {
        (failedChecks, wasUsed) = (0, false)
        let old = listener?.listener
        listener = nil
        closeConnections()
        await old?.close()
    }

    private func followAddress() async {
        guard !isStopped else { return }
        guard let host = address() else {
            await closeListener()
            if !isStopped { state = .waitingForAddress }
            return
        }
        if let listener, listener.host == host { return }
        await closeListener()
        guard !isStopped else { return }
        let id = listenersMade + 1
        do {
            let new = try PhoneListener(host: host, port: port) { [weak self] socket, peer in
                Task { if let self { await self.accept(socket, from: peer, listener: id) } else { await socket.close() } }
            } onEnd: { [weak self] error in
                Task { await self?.ended(listener: id, error) }
            }
            listenersMade = id
            listener = (new, host)
            state = .listening(host: host, port: new.port)
        } catch { state = .failed(Self.reason(error)) }
    }

    private func ended(listener id: Int, _ error: any Error) {
        guard listenersMade == id, listener != nil else { return }
        listener = nil // the next look makes a new one
        state = .failed(Self.reason(error))
    }

    private static func reason(_ error: any Error) -> String {
        if let error = error as? POSIXError { return error.code == .EADDRINUSE ? "Another program uses the port" : String(cString: strerror(error.code.rawValue)) }
        return error.localizedDescription
    }

    private func accept(_ socket: PhoneSocket, from peer: String, listener id: Int) async {
        guard !isStopped, listener != nil, listenersMade == id, allowsPeer(peer) else { return await socket.close() }
        // When too many wait without a key, the oldest of them goes. So silent connections cannot keep the iPhone out.
        let waiting = connections.filter { !$0.value.hasPlace }
        if waiting.count >= limits.connections, let oldest = waiting.min(by: { $0.value.number < $1.value.number }) {
            oldest.value.socket.cancel()
            connections[oldest.key] = nil
        }
        lastNumber += 1
        let id = ObjectIdentifier(socket)
        connections[id] = Open(socket: socket, number: lastNumber)
        Task.detached { [router, limits] in
            await PhoneLinkConnection(socket: socket, limits: limits, router: router).serve { await self.takePlace(id) }
            await socket.close()
            await self.ended(id)
        }
    }

    /// For a request with the right key. False when all places are taken: the iPhone tries again.
    private func takePlace(_ id: ObjectIdentifier) -> Bool {
        guard !isStopped, connections[id] != nil, connections.values.count(where: \.hasPlace) < limits.connections else { return false }
        connections[id]?.hasPlace = true
        wasUsed = true
        return true
    }

    private func ended(_ id: ObjectIdentifier) { connections[id] = nil }

    var openConnections: Int { connections.count }
}

/// One connection with one request.
struct PhoneLinkConnection: Sendable {
    enum Problem: Error { case tooLarge }

    let socket: PhoneSocket
    let limits: PhoneLinkServer.Limits
    let router: any HTTPRouter

    /// `takePlace` is asked after the key was right.
    func serve(takePlace: () async -> Bool) async {
        guard let (data, rest) = try? await Self.readHead(from: socket, within: limits.head) else { return }
        guard let head = HTTPRequestHead(data) else { return await finish(router.problem(400, "This is not a request.")) }
        if let refusal = router.refusal(head) {
            if let length = head.contentLength, length > rest.count, length <= limits.drain, head.headers["expect"] == nil {
                let end = ContinuousClock.now + .seconds(limits.idle * 2)
                try? await read(length - rest.count, until: end) { _ in }
            }
            return await finish(refusal)
        }
        guard await takePlace() else { return await finish(router.problem(503, "The Mac is busy. Try again later.")) }
        var body = rest
        let length = head.contentLength ?? 0
        if length > body.count {
            if head.headers["expect"] != nil { try? await socket.send(Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), within: limits.idle) }
            body.reserveCapacity(length)
            guard (try? await read(length - body.count, { body.append($0) })) != nil else { return }
        }
        let whole = Data(body.prefix(length))
        await finish(withinWorkLimit { await router.answer(head, body: whole) })
    }

    /// A request from the server to itself. True when the answer is good. It does not count as contact from the iPhone.
    static func selfCheck(host: String, port: Int, key: String, limit: TimeInterval, expecting good: String = "HTTP/1.1 200 ") async -> Bool {
        guard let socket = try? await PhoneSocket.connect(host: host, port: port, within: limit) else { return false }
        let request = "GET /v1/hello HTTP/1.1\r\nHost: \(host)\r\nAuthorization: Bearer \(key)\r\n\(PhoneLinkRouter.selfCheckHeader): 1\r\n\r\n"
        var works = false
        if (try? await socket.send(Data(request.utf8), within: limit)) != nil,
           let head = try? await readHead(from: socket, within: limit).0 {
            works = String(decoding: head, as: UTF8.self).hasPrefix(good)
        }
        await socket.close()
        return works
    }

    /// The limit is for the whole head, so that a connection cannot stay with one byte now and then.
    private static func readHead(from socket: PhoneSocket, within seconds: TimeInterval) async throws -> (Data, Data) {
        let end = ContinuousClock.now + .seconds(seconds)
        var data = Data()
        while true {
            if let end = data.range(of: Data("\r\n\r\n".utf8)) { return (Data(data[..<end.lowerBound]), Data(data[end.upperBound...])) }
            guard data.count <= HTTPRequestHead.maximumBytes else { throw Problem.tooLarge }
            data.append(try await socket.receive(within: ContinuousClock.now.duration(to: end) / .seconds(1)))
        }
    }

    private func read(_ count: Int, until end: ContinuousClock.Instant? = nil, _ take: (Data) -> Void) async throws {
        var missing = count
        while missing > 0 {
            let data = try await socket.receive(within: min(limits.idle, end.map { ContinuousClock.now.duration(to: $0) / .seconds(1) } ?? limits.idle))
            missing -= data.count
            take(data)
        }
    }

    /// The work itself goes on when it takes too long: it cannot be cut off without harm. The iPhone asks again, and doing it
    /// again does no harm either.
    private func withinWorkLimit(_ work: @escaping @Sendable () async -> HTTPAnswer) async -> HTTPAnswer {
        let (answers, first) = AsyncStream.makeStream(of: HTTPAnswer.self)
        let timer = Task { [limits, router] in
            try await Task.sleep(for: .seconds(limits.work))
            first.yield(router.problem(503, "This takes too long. Try again later."))
        }
        Task { first.yield(await work()) }
        defer { timer.cancel() }
        for await answer in answers { return answer }
        return router.problem(503, "The Mac cannot do this now. Try again later.")
    }

    private func finish(_ wanted: HTTPAnswer) async {
        var answer = wanted
        var file: FileHandle?
        var length = 0
        if case .file(let url) = answer.body {
            if let handle = try? FileHandle(forReadingFrom: url), let size = try? handle.seekToEnd(), (try? handle.seek(toOffset: 0)) != nil {
                (file, length) = (handle, Int(size))
            } else {
                answer = router.problem(503, "The audio could not be read.")
            }
        }
        defer { try? file?.close() }
        if case .data(let data) = answer.body { length = data.count }
        var head = "HTTP/1.1 \(answer.status) \(HTTPAnswer.reason(answer.status))\r\nContent-Length: \(length)\r\nConnection: close\r\n"
        for (name, value) in answer.headers.sorted(by: { $0.key < $1.key }) { head += "\(name): \(value)\r\n" }
        do {
            var rest = Data((head + "\r\n").utf8)
            if case .data(let data) = answer.body { rest.append(data) }
            // In parts, so that the time limit fits also a slow mobile link.
            while !rest.isEmpty {
                try await socket.send(Data(rest.prefix(Self.part)), within: limits.idle * 2)
                rest = rest.dropFirst(Self.part)
            }
            while let chunk = try file?.read(upToCount: Self.part), !chunk.isEmpty { try await socket.send(chunk, within: limits.idle * 2) }
            await socket.finishSending()
            // The other side closes when it has everything. Closing first could cut off the end of the answer.
            let end = ContinuousClock.now + .seconds(limits.idle)
            while true { _ = try await socket.receive(within: ContinuousClock.now.duration(to: end) / .seconds(1)) }
        } catch {}
    }

    private static let part = 64 * 1024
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
