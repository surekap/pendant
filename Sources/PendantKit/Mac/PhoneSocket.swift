import Domain
import Foundation

/// A TCP connection with plain sockets. Network.framework is not used: its listener says "ready" on a Tailscale address,
/// but connections to it fail there (seen on macOS 27).
///
/// Everything that can wait runs on a queue of its own, one call after the other. So the file descriptor is closed one time,
/// on that queue, and never while a read or a write uses it.
final class PhoneSocket: @unchecked Sendable {
    enum Problem: Error { case ended, tooSlow }

    private let queue = DispatchQueue(label: "\(AppIdentity.bundleIdentifier).phone-socket")
    private let lock = NSLock()
    private var descriptor: Int32
    private var isCancelled = false

    /// Takes over `descriptor`.
    init(_ descriptor: Int32) {
        self.descriptor = descriptor
        Self.prepare(descriptor)
    }

    deinit { if descriptor >= 0 { Darwin.close(descriptor) } }

    static func prepare(_ descriptor: Int32) {
        // Without this, writing to a connection that the iPhone closed ends the app.
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
    }

    static func connect(host: String, port: Int, within seconds: TimeInterval) async throws -> PhoneSocket {
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw error(errno) }
        let socket = PhoneSocket(descriptor)
        do {
            try await socket.run { descriptor in
                guard var address = sockaddr_in(host: host, port: port) else { throw Problem.ended }
                let result = address.withSocketAddress { Darwin.connect(descriptor, $0, $1) }
                if result == 0 { return }
                guard errno == EINPROGRESS || errno == EINTR else { throw Self.error(errno) }
                try socket.wait(descriptor, for: POLLOUT, until: .now + .seconds(seconds))
                var code: Int32 = 0, size = socklen_t(MemoryLayout<Int32>.size)
                guard getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &code, &size) == 0, code == 0 else { throw Self.error(code) }
            }
        } catch {
            await socket.close()
            throw error
        }
        return socket
    }

    /// At least one byte. Throws at the end.
    func receive(within seconds: TimeInterval) async throws -> Data {
        try await run { [self] descriptor in
            let end = ContinuousClock.now + .seconds(seconds)
            var buffer = [UInt8](repeating: 0, count: 256 * 1024)
            while true {
                guard !cancelled else { throw Problem.ended }
                let count = recv(descriptor, &buffer, buffer.count, 0)
                if count > 0 { return Data(buffer[..<count]) }
                if count == 0 { throw Problem.ended }
                switch errno {
                case EINTR: continue
                case EAGAIN: try wait(descriptor, for: POLLIN, until: end)
                default: throw Self.error(errno)
                }
            }
        }
    }

    /// All of it, or an error.
    func send(_ data: Data, within seconds: TimeInterval) async throws {
        try await run { [self] descriptor in
            let end = ContinuousClock.now + .seconds(seconds)
            try data.withUnsafeBytes { bytes in
                var sent = 0
                while sent < bytes.count {
                    guard !cancelled else { throw Problem.ended }
                    let count = Darwin.send(descriptor, bytes.baseAddress! + sent, bytes.count - sent, 0)
                    if count >= 0 { sent += count; continue }
                    switch errno {
                    case EINTR: continue
                    case EAGAIN: try wait(descriptor, for: POLLOUT, until: end)
                    case ENOBUFS:
                        usleep(20_000)
                        guard .now < end else { throw Problem.tooSlow }
                    default: throw Self.error(errno)
                    }
                }
            }
        }
    }

    /// Nothing more to send. The other side can still read what is on its way.
    func finishSending() async { _ = try? await run { _ = shutdown($0, SHUT_WR) } }

    /// Ends every read and write at once, also one that waits now. Can be called from anywhere.
    func cancel() {
        lock.withLock {
            isCancelled = true
            if descriptor >= 0 { shutdown(descriptor, SHUT_RDWR) }
        }
    }

    func close() async {
        cancel()
        await withCheckedContinuation { done in
            queue.async { [self] in
                lock.withLock {
                    if descriptor >= 0 { Darwin.close(descriptor) }
                    descriptor = -1
                }
                done.resume()
            }
        }
    }

    private var cancelled: Bool { lock.withLock { isCancelled } }

    private func run<T: Sendable>(_ work: @escaping @Sendable (Int32) throws -> T) async throws -> T {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { done in
                queue.async { [self] in
                    let (descriptor, ended) = lock.withLock { (self.descriptor, isCancelled) }
                    done.resume(with: Result { if ended || descriptor < 0 { throw Problem.ended }; return try work(descriptor) })
                }
            }
        } onCancel: { cancel() }
    }

    /// Returns also for an error on the connection: the next call finds it.
    private func wait(_ descriptor: Int32, for events: Int32, until end: ContinuousClock.Instant) throws {
        while true {
            guard !cancelled else { throw Problem.ended }
            let left = ContinuousClock.now.duration(to: end)
            guard left > .zero else { throw Problem.tooSlow }
            var item = pollfd(fd: descriptor, events: Int16(events), revents: 0)
            // `shutdown` ends the wait at once. The second is only for safety.
            let count = poll(&item, 1, Int32(min(1_000, max(1, left / .milliseconds(1)))))
            if count > 0 { return }
            if count < 0, errno != EINTR { throw Self.error(errno) }
        }
    }

    static func error(_ code: Int32) -> POSIXError { POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
}

/// Takes connections at one address, on a thread of its own.
final class PhoneListener: @unchecked Sendable {
    let port: Int
    private let descriptor: Int32
    /// A byte in the pipe wakes the thread.
    private let wakeRead: Int32, wakeWrite: Int32
    private let lock = NSLock()
    private var isClosing = false, hasEnded = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    /// `onEnd` gets the error when the listener ends by itself.
    init(host: String, port: Int, onConnection: @escaping @Sendable (PhoneSocket, _ peer: String) -> Void, onEnd: @escaping @Sendable (any Error) -> Void) throws {
        guard (0...65_535).contains(port), var address = sockaddr_in(host: host, port: port) else { throw PhoneSocket.error(EINVAL) }
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw PhoneSocket.error(errno) }
        func fail() -> POSIXError { let error = PhoneSocket.error(errno); Darwin.close(descriptor); return error }
        PhoneSocket.prepare(descriptor)
        var on: Int32 = 1
        // Connections of the last run that are not quite over must not keep the port busy.
        guard setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size)) == 0,
              address.withSocketAddress({ Darwin.bind(descriptor, $0, $1) }) == 0, Darwin.listen(descriptor, 64) == 0 else { throw fail() }
        var bound = sockaddr_in(), size = socklen_t(MemoryLayout<sockaddr_in>.size)
        guard bound.withSocketAddress({ pointer, _ in getsockname(descriptor, UnsafeMutablePointer(mutating: pointer), &size) }) == 0 else { throw fail() }
        var pipe: [Int32] = [-1, -1]
        guard Darwin.pipe(&pipe) == 0 else { throw fail() }
        for end in pipe { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
        self.port = Int(UInt16(bigEndian: bound.sin_port))
        self.descriptor = descriptor
        (wakeRead, wakeWrite) = (pipe[0], pipe[1])
        let thread = Thread { [self] in
            let problem = acceptAll(onConnection)
            end()
            if let problem { onEnd(problem) }
        }
        thread.name = "phone-link-listener"
        thread.start()
    }

    /// Returns when the port is free again.
    func close() async {
        await withCheckedContinuation { done in
            lock.withLock {
                if hasEnded { done.resume(); return }
                waiting.append(done)
                if !isClosing { isClosing = true; var byte: UInt8 = 1; _ = write(wakeWrite, &byte, 1) }
            }
        }
    }

    private func end() {
        let waiting = lock.withLock {
            for one in [descriptor, wakeRead, wakeWrite] { Darwin.close(one) }
            hasEnded = true
            defer { self.waiting = [] }
            return self.waiting
        }
        for one in waiting { one.resume() }
    }

    /// Nil when it was closed.
    private func acceptAll(_ onConnection: (PhoneSocket, String) -> Void) -> (any Error)? {
        while true {
            var items = [pollfd(fd: wakeRead, events: Int16(POLLIN), revents: 0), pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)]
            if poll(&items, 2, -1) < 0 {
                if errno == EINTR { continue }
                return PhoneSocket.error(errno)
            }
            if items[0].revents != 0 { return nil }
            if items[1].revents & Int16(POLLNVAL) != 0 { return PhoneSocket.error(EBADF) }
            var address = sockaddr_in(), size = socklen_t(MemoryLayout<sockaddr_in>.size)
            let new = address.withSocketAddress { pointer, _ in accept(descriptor, UnsafeMutablePointer(mutating: pointer), &size) }
            guard new < 0 else {
                var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                let peer = inet_ntop(AF_INET, &address.sin_addr, &text, socklen_t(text.count)).map { String(cString: $0) } ?? ""
                onConnection(PhoneSocket(new), peer)
                continue
            }
            switch errno {
            case EINTR, ECONNABORTED, EAGAIN, EPROTO: continue // that one is gone already
            case EMFILE, ENFILE, ENOBUFS, ENOMEM:
                // The connection stays in the line, so `poll` would return at once. Other work gives something back meanwhile.
                var wake = pollfd(fd: wakeRead, events: Int16(POLLIN), revents: 0)
                _ = poll(&wake, 1, 500)
            default: return PhoneSocket.error(errno)
            }
        }
    }
}

extension sockaddr_in {
    init?(host: String, port: Int) {
        guard (0...65_535).contains(port) else { return nil }
        self.init()
        sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        sin_family = sa_family_t(AF_INET)
        sin_port = in_port_t(port).bigEndian
        guard inet_pton(AF_INET, host, &sin_addr) == 1 else { return nil }
    }

    fileprivate mutating func withSocketAddress<T>(_ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
        withUnsafeMutablePointer(to: &self) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { body(UnsafePointer($0), socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
    }
}
