import Domain
import Foundation

/// The answer of the Mac to one call.
public struct CloudAnswer: Sendable {
    public enum Body: Equatable, Sendable {
        case data(Data)
        /// A temporary file: move it, or it goes when `deliver` returns.
        case file(URL)
    }
    public var status: Int
    public var headers: [String: String]
    public var body: Body
}

/// The life of one call. For the log, because nobody could test a whole night.
public struct CloudTimes: Equatable, Sendable {
    public var madeAt: Date
    /// By the clock of iCloud.
    public var landedAt: Date?
    /// By the clock of the Mac.
    public var answeredAt: Date?
    public var cameAt: Date
    public var bytes: Int
    public var wasInBackground: Bool

    public var text: String {
        func seconds(_ date: Date?) -> String { date.map { "\(Int($0.timeIntervalSince(madeAt).rounded()))" } ?? "unknown" }
        return "made=\(madeAt.ISO8601Format()) in-icloud-after=\(seconds(landedAt)) mac-after=\(seconds(answeredAt)) here-after=\(seconds(cameAt)) bytes=\(bytes) background=\(wasInBackground)"
    }
}

public enum CloudSendProblem: Error, Equatable, Sendable {
    /// iCloud Keychain did not bring the key of the Mac yet.
    case noKey
    /// 400 MB wait for the Mac.
    case limit
    /// The person must say "go on" first.
    case stopped
    /// This one is on its way already.
    case isOpen
    case iCloudIsFull
    /// The Mac took it, and no answer came. Everything can be sent again without harm.
    case lost
    case cancelled
    case other(String)

    public var text: String {
        switch self {
        case .noKey: "no-key"
        case .limit: "limit"
        case .stopped: "stopped"
        case .isOpen: "is-open"
        case .iCloudIsFull: "storage-full"
        case .lost: "answer-lost"
        case .cancelled: "cancelled"
        case .other(let text): text
        }
    }
}

public enum CloudDelivery: Sendable {
    /// Exactly one for each call that `send` took. After a stop of the app at a bad moment it can come a second time.
    case answered(String, CloudAnswer, CloudTimes)
    case failed(String, CloudSendProblem)
    /// The library, by itself: `LibrarySnapshot` as JSON.
    case library(Data, madeAt: Date)
    case stopped(String)
    case note(String)
}

/// The iPhone's side of the iCloud link. It confirms nothing: an answer goes to the same code as one over the network.
public actor CloudPhoneDesk {
    struct State: Codable, Equatable {
        struct Call: Codable, Equatable {
            /// The name that the caller gave.
            var name: String
            var madeAt: Date
            var bytes: Int
            var inBackground: Bool
            var landedAt: Date?
            var isSaved = false
            /// The parts of the answer that are here, and how many there are.
            var parts: Set<Int> = []
            var reply: CloudReply?
            var lastCheck: Date?
            /// The Mac took it out of iCloud.
            var goneAt: Date?
            /// The ID of its key.
            var key: String?
            /// The screen said that the Mac did not answer in time.
            var isLate: Bool?
        }
        var calls: [UUID: Call] = [:]
        /// Messages of the Mac that could not be downloaded or opened yet.
        var missing: Set<String> = []
        var lastLibrary: Date?
        var stopped: String?
        /// The note of the Mac that has the link, as iCloud showed it last.
        var owner: CloudOwner?
        /// Since when the note is here and its key is not.
        var keyMissingSince: Date?
        /// The Apple Account that this link belongs to.
        var account: String?
        var isSignedOut: Bool?
        /// The key of the last answer: this Mac answered.
        var answeredWith: String?
    }

    static let checkAfter: TimeInterval = 3_600
    static let lostAfter: TimeInterval = 3_600
    /// iCloud Keychain needs some minutes at most.
    static let keyComesWithin: TimeInterval = 900
    static let signedOut = "This iPhone was signed out of iCloud."
    static let otherAccount = "Another Apple Account is signed in on this iPhone."

    private(set) var state: State
    private let files: CloudFiles
    private let keys: any CloudKeys
    private let link: any CloudLink
    private let limit: Int
    /// The only Mac that this iPhone may talk with, when iCloud helps a link over Tailscale. Nil: the Mac that has the link.
    private let only: String?
    private let clock: @Sendable () -> Date
    private let deliver: @Sendable (CloudDelivery) async -> Void
    private var sending: Task<Void, Never>?
    private var problem: CloudStatus? = .starting
    private var isFull = false
    /// The app is busy with them now. The same message can come a second time meanwhile.
    private var finishing: Set<UUID> = []
    private var newestLibrary: Date?
    private var missingPause = MissingPause(), lastKey: String?

    public init(folder: URL, keys: any CloudKeys, link: any CloudLink, limit: Int = CloudLimits.toMac, only: String? = nil, clock: @escaping @Sendable () -> Date = { Date() },
                deliver: @escaping @Sendable (CloudDelivery) async -> Void) throws {
        files = try CloudFiles(folder: folder)
        var state = files.load(State.self) ?? State()
        if let only {
            // Calls of the run before can be for another Mac. They must not go out, and their answers do not count.
            let mine = Set(((try? keys.keys()) ?? []).filter { $0.mac == only }.map(\.id))
            state.calls = state.calls.filter { $0.value.key.map(mine.contains) ?? false }
        }
        self.state = state
        (self.keys, self.link, self.limit, self.only, self.clock, self.deliver) = (keys, link, limit, only, clock, deliver)
    }

    /// The names of the calls without an answer. Ask before `start`: answers can come during it.
    public var open: Set<String> { Set(state.calls.values.map(\.name)) }
    public var stopped: String? { state.stopped }
    public var owner: CloudOwner? { state.owner }
    public var status: CloudStatus {
        if let stopped = state.stopped { return state.isSignedOut == true ? .noAccount : .stopped(stopped) }
        if let problem { return problem }
        if (try? key()) ?? nil == nil {
            guard let owner = state.owner else { return .waitsForMac }
            if let only, owner.mac != only { return .otherMac }
            if owner.isOff { return .macIsOff }
            return state.keyMissingSince.map { clock().timeIntervalSince($0) >= Self.keyComesWithin } == true ? .noKeychain : .keyIsComing
        }
        return isFull ? .full : state.answeredWith != state.owner?.key ? .waitsForAnswer : state.calls.values.contains { $0.isLate == true && $0.reply == nil } ? .macIsSilent : .ready
    }

    /// The key of the Mac that has the link. An older one is of no use: that Mac does not answer any more. Without the note
    /// no Mac has the link. The newest key can be here before its note.
    private func key() throws -> TransferKey? {
        guard let newest = try known().max(by: { ($0.madeAt, $0.id) < ($1.madeAt, $1.id) }) else { return nil }
        guard let owner = state.owner, only == nil || owner.mac == only else { return nil }
        return !owner.isOff && (newest.id == owner.key || newest.madeAt > owner.madeAt) ? newest : nil
    }
    private func known() throws -> [TransferKey] { try keys.keys().filter { only == nil || $0.mac == only } }
    /// What waits for the Mac, by our own count.
    public var bytes: Int { state.calls.values.reduce(0) { $0 + $1.bytes } }

    public func start() async {
        files.removeOthers(out: Set(state.calls.filter { !$0.value.isSaved }.keys.map(CloudName.call)),
                           came: Set(state.calls.flatMap { id, call in call.parts.map { CloudName.reply(id, $0) } }))
        if state.owner == nil { await askAboutTheLink() }
        guard state.stopped == nil else { return }
        for (id, call) in state.calls where !call.isSaved && call.reply == nil {
            let name = CloudName.call(id), file = files.out(name)
            // Without its file, nothing would ever end it, and its pages would wait for ever.
            guard FileManager.default.fileExists(atPath: file.path) else { await fail(id, .lost); continue }
            await link.put(name, in: .toMac, file: file)
        }
        for id in state.calls.keys { await finish(id) } // the app ended before an answer was used
    }

    @discardableResult
    private func save() -> Bool { (try? files.save(state)) != nil }

    // MARK: Calls

    /// Returns when the call is on the disk. `name` is any text of the caller.
    public func send(_ name: String, _ method: String, _ target: String, headers: [String: String] = [:], body: Data = Data(), inBackground: Bool = false) async throws {
        guard state.stopped == nil else { throw CloudSendProblem.stopped }
        guard !open.contains(name) else { throw CloudSendProblem.isOpen }
        guard let key = try? key() else { throw CloudSendProblem.noKey }
        // A question is small and always fits: without it, the person could not see why nothing goes on.
        guard body.count < 100_000 || bytes + body.count <= limit else { throw CloudSendProblem.limit }
        let id = UUID(), mine = CloudName.call(id), now = clock()
        let sealed = try CloudSeal.seal(CloudFrame.encode(CloudCall(id: id, madeAt: now, method: method, target: target, headers: headers), body), with: key, box: .toMac, name: mine)
        try sealed.write(to: files.out(mine), options: .atomic)
        state.calls[id] = .init(name: name, madeAt: now, bytes: sealed.count, inBackground: inBackground, key: key.id)
        do { try files.save(state) } catch {
            state.calls[id] = nil
            files.remove(files.out(mine))
            throw error
        }
        await link.put(mine, in: .toMac, file: files.out(mine))
        sendSoon()
    }

    private func sendSoon() {
        guard sending == nil else { return }
        // Detached: a plain `Task` would still count as the callback of the engine, and its send would end the app.
        sending = Task.detached { await self.sendNow() }
    }

    private func sendNow() async {
        await link.send()
        sending = nil
    }

    /// A question took too long, and the person was told so. Its answer can still come.
    public func nobodyWaits(for name: String) {
        guard let id = state.calls.first(where: { $0.value.name == name })?.key else { return }
        state.calls[id]?.isLate = true
        save()
    }

    /// The Mac can have taken it already. That does no harm. Nothing is delivered for these.
    public func cancel(_ names: Set<String>? = nil) async {
        for (id, call) in state.calls where names?.contains(call.name) ?? true {
            forget(id)
            await link.remove(CloudName.call(id), from: .toMac)
        }
        save()
        sendSoon()
    }

    private func forget(_ id: UUID) {
        guard let call = state.calls.removeValue(forKey: id) else { return }
        files.remove(files.out(CloudName.call(id)))
        for part in call.parts { files.remove(files.came(CloudName.reply(id, part))) }
    }

    private func fail(_ id: UUID, _ problem: CloudSendProblem) async {
        guard let name = state.calls[id]?.name else { return }
        forget(id)
        save()
        await deliver(.failed(name, problem))
    }

    // MARK: Events

    /// False when the notes could not be saved: after a new start, this desk would know nothing of the event.
    @discardableResult
    public func handle(_ event: CloudEvent) async -> Bool {
        switch event {
        case .saved(let name, let landedAt): await saved(name, landedAt)
        case .notSaved(let name, .stillThere): await saved(name, nil)
        case .notSaved(let name, let problem):
            guard let id = CloudName.callID(name), state.calls[id] != nil else { break }
            await link.remove(name, from: .toMac)
            if problem == .full { isFull = true }
            await fail(id, problem == .full ? .iCloudIsFull : .other("\(problem)"))
        case .removed(let name): state.missing.remove(name)
        case .cameWithoutFile(let name): if CloudName.isKnown(name) { state.missing.insert(name) }
        case .came(let name, let data, _): await came(name, data)
        case .cleared(let reason): await stop(reason)
        case .signedOut:
            guard state.stopped == nil else { break }
            state.isSignedOut = true
            await stop(Self.signedOut)
        case .note(let text): await deliver(.note(text))
        }
        return save()
    }

    private func stop(_ reason: String) async {
        state.stopped = reason
        state.missing = []
        for id in Array(state.calls.keys) { await fail(id, .cancelled) }
        save()
        await deliver(.stopped(reason))
    }

    private func saved(_ name: String, _ landedAt: Date?) async {
        guard let id = CloudName.callID(name) else { return }
        // It was cancelled, and Apple's service had it already. Nobody else would delete it.
        guard state.calls[id] != nil else {
            await link.remove(name, from: .toMac)
            return sendSoon()
        }
        isFull = false
        state.calls[id]?.isSaved = true
        state.calls[id]?.landedAt = landedAt
        // The note first: an unsaved call without its file is lost.
        if (try? files.save(state)) != nil { files.remove(files.out(name)) }
    }

    private func came(_ name: String, _ sealed: Data) async {
        guard CloudName.isKnown(name), CloudName.callID(name) == nil else { return }
        let reply: CloudReply, content: Data
        do {
            (reply, content) = try CloudFrame.decode(CloudReply.self, CloudSeal.open(sealed, keys: known(), box: .toPhone, name: name))
        } catch CloudSealError.damaged {
            await deliver(.note("a message of the Mac could not be opened"))
            return await remove(name)
        } catch { // the key comes later, perhaps
            state.missing.insert(name)
            return
        }
        state.missing.remove(name)
        guard let id = reply.call else {
            // Only a newer one: iCloud does not promise the order.
            // And only of the Mac that has the link now.
            if [state.lastLibrary, newestLibrary].compactMap({ $0 }).max().map({ reply.madeAt > $0 }) ?? true, let newest = try? key(), CloudSeal.keyID(sealed) == newest.id, let data = reply.isPacked ? try? CloudPack.unpack(content) : content {
                newestLibrary = reply.madeAt
                await deliver(.library(data, madeAt: reply.madeAt))
                state.lastLibrary = max(reply.madeAt, state.lastLibrary ?? .distantPast)
            }
            return await remove(name)
        }
        // A second answer to one call, or one that nobody waits for any more.
        guard let call = state.calls[id], call.reply.map({ $0.parts == reply.parts }) ?? true, name == CloudName.reply(id, reply.part),
              (0..<reply.parts).contains(reply.part), !call.parts.contains(reply.part) else { return await remove(name) }
        do { try content.write(to: files.came(name), options: .atomic) } catch {
            state.missing.insert(name)
            return
        }
        state.answeredWith = CloudSeal.keyID(sealed)
        for (other, old) in state.calls where old.madeAt < call.madeAt { state.calls[other]?.isLate = nil } // the Mac is not silent
        state.calls[id]?.reply = reply
        state.calls[id]?.parts.insert(reply.part)
        state.calls[id]?.goneAt = nil // the next part has time again
        state.calls[id]?.lastCheck = clock()
        state.calls[id]?.landedAt = reply.landedAt ?? call.landedAt
        save()
        await remove(name) // the part is on the disk here
        await finish(id)
    }

    private func remove(_ name: String) async {
        await link.remove(name, from: .toPhone)
        sendSoon()
    }

    private func finish(_ id: UUID) async {
        guard let call = state.calls[id], let reply = call.reply, call.parts.count == reply.parts, finishing.insert(id).inserted else { return }
        defer { finishing.remove(id) }
        let first = files.came(CloudName.reply(id, 0)), body: CloudAnswer.Body
        do {
            if reply.parts == 1 {
                let data = try Data(contentsOf: first)
                body = .data(reply.isPacked ? try CloudPack.unpack(data) : data)
            } else {
                let whole = files.came(CloudName.call(id))
                files.remove(whole)
                _ = FileManager.default.createFile(atPath: whole.path, contents: nil)
                let handle = try FileHandle(forWritingTo: whole)
                defer { try? handle.close() }
                for part in 0..<reply.parts { try handle.write(contentsOf: Data(contentsOf: files.came(CloudName.reply(id, part)))) }
                body = .file(whole)
            }
        } catch { return await fail(id, .other("answer-not-readable")) }
        let times = CloudTimes(madeAt: call.madeAt, landedAt: call.landedAt, answeredAt: reply.madeAt, cameAt: clock(), bytes: call.bytes, wasInBackground: call.inBackground)
        await deliver(.answered(call.name, CloudAnswer(status: reply.status, headers: reply.headers, body: body), times))
        if case .file(let whole) = body { files.remove(whole) }
        forget(id)
        save()
    }

    // MARK: The clock

    /// At each wake of the app, and when the person asks.
    public func look() async {
        await askAboutTheLink()
        guard state.stopped == nil else { return }
        // A key that came late opens messages that are here already.
        let newestKey = try? key()?.id
        if newestKey != lastKey { (missingPause, lastKey) = (MissingPause(), newestKey) }
        if missingPause.isOver(at: clock(), isEmpty: state.missing.isEmpty) { for name in state.missing { await link.again(name, from: .toPhone) } }
        await link.look()
        // Another key is the newest now: a new Mac, or a Mac that lost its key. The old one is not read any more.
        if let newest = try? key() {
            for (id, call) in state.calls where call.key != newest.id && call.reply == nil {
                await link.remove(CloudName.call(id), from: .toMac)
                await fail(id, .lost)
            }
            sendSoon()
        }
        // Also an answer that lost one of its parts.
        for (id, call) in state.calls where call.isSaved || call.reply != nil {
            let now = clock()
            // Its answer can have come while this waited for iCloud.
            if let gone = call.goneAt {
                guard state.calls[id]?.goneAt == gone, !finishing.contains(id) else { continue }
                if now.timeIntervalSince(gone) >= Self.lostAfter { await fail(id, .lost) }
            } else if now.timeIntervalSince(call.lastCheck ?? call.madeAt) >= Self.checkAfter {
                // While it is still there, the Mac is away. That is no error.
                guard let isThere = await link.isThere(CloudName.call(id), in: .toMac), state.calls[id] != nil else { continue }
                state.calls[id]?.lastCheck = now
                if !isThere { state.calls[id]?.goneAt = now }
            }
        }
        save()
    }

    private func askAboutTheLink() async {
        defer { save() }
        let account = await link.account()
        guard case .ready(let person) = account else { return problem = CloudStatus(account) }
        if let known = state.account, known != person {
            state.isSignedOut = nil
            if state.stopped != Self.otherAccount { await stop(Self.otherAccount) }
            return
        }
        if state.isSignedOut == true { (state.stopped, state.isSignedOut) = (nil, nil) } // the same person is back
        guard state.stopped == nil else { return }
        state.account = person
        do { state.owner = try await link.owner() } catch CloudProblem.deleted { state.owner = nil } catch { return problem = .notReachable } // the old note stays
        problem = nil
        do {
            let isMissing = try key() == nil && state.owner?.isOff == false
            state.keyMissingSince = isMissing ? state.keyMissingSince ?? clock() : nil
        } catch { problem = .keychainFailed }
    }

    /// The person wants to go on after the link stopped.
    public func goOn() {
        (state.stopped, state.account, state.isSignedOut) = (nil, nil, nil)
        save()
    }

    /// For the tests.
    func idle() async { while let sending { await sending.value } }
}
