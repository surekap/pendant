import Domain
import Foundation

/// The Mac's side of the iCloud link: it gives each call to the same router as the server for Tailscale.
///
/// A call goes to the disk first, and the work is done outside the handler of the events. A deletion that was asked for
/// inside the handler waited for the next look, 9 minutes in the test. Now each piece of work starts a send itself.
public actor CloudMacDesk {
    struct State: Codable, Equatable {
        struct Call: Codable, Equatable {
            var cameAt: Date
            var landedAt: Date?
            /// The names of the parts of the answer that iCloud does not have yet. Nil: not answered.
            var parts: Set<String>?
            /// The call had to leave iCloud before its answer, because iCloud was full.
            var madeSpace = false
        }
        struct Sent: Codable, Equatable { var bytes: Int; var at: Date; var isSaved = false }

        var calls: [String: Call] = [:]
        /// Answers and libraries that the iPhone did not take yet, as far as this Mac knows.
        var sent: [String: Sent] = [:]
        /// Messages that must leave `ToMac`.
        var removing: Set<String> = []
        /// Messages that could not be downloaded.
        var missing: Set<String> = []
        var lastCall: Date?
        var lastLibrary: Date?
        var library: String?
        var stopped: String?
        /// The name of this Mac in its keys. It stays when the rest is forgotten.
        var mac: String?
        /// The Apple Account that this link belongs to.
        var account: String?
        var isSignedOut: Bool?
        /// Calls that need nothing more, and when they ended. A message can come two times, also after its deletion.
        var done: [String: Date]?
    }

    static let otherMac = "Another Mac has the iCloud link."
    static let signedOut = "This Mac was signed out of iCloud."
    static let otherAccount = "Another Apple Account is signed in on this Mac."
    static let askAgainAfter: TimeInterval = 600
    /// `look` does all that there is to do. Between two of them, `fetch` only asks for new calls.
    public static let lookEvery: TimeInterval = 900
    /// A copy of a message that was on its way comes much earlier than this.
    static let doneFor: TimeInterval = 86_400

    private(set) var state: State
    private let files: CloudFiles
    private let keys: any CloudKeys
    private let link: any CloudLink
    private let router: PhoneLinkRouter
    /// If the mark of a link code is the one of this Mac now. See `CloudMark`.
    private let knows: @Sendable (String) async -> Bool
    private let clock: @Sendable () -> Date
    private let note: @Sendable (String) -> Void
    private var work: Task<Void, Never>?
    private var mustWork = false
    private var missingPause = MissingPause()
    private var isMakingLibrary = false
    /// iCloud said in this run that this Mac has the link. Before that, nothing is answered.
    private var hasLink = false
    /// Why it does not have it.
    private var waiting: CloudStatus = .starting
    private var isFull = false
    private var settingUp: Task<Void, Never>?
    /// Calls with a key that this Mac does not have, for the log.
    private var locked: Set<String> = []

    public init(folder: URL, keys: any CloudKeys, link: any CloudLink, handlers: PhoneLinkHandlers, knows: @escaping @Sendable (String) async -> Bool = { _ in false }, clock: @escaping @Sendable () -> Date = { Date() },
                note: @escaping @Sendable (String) -> Void = { _ in }) throws {
        files = try CloudFiles(folder: folder)
        state = files.load(State.self) ?? State()
        router = PhoneLinkRouter(key: PhoneLinkCode.newKey(), handlers: handlers) // the seal takes the place of the key
        (self.keys, self.link, self.knows, self.clock, self.note) = (keys, link, knows, clock, note)
        if state.mac == nil {
            state.mac = UUID().uuidString
            try files.save(state)
        }
    }

    /// Why the link stopped until a person says "go on".
    public var stopped: String? { state.stopped }
    public var lastCall: Date? { state.lastCall }

    /// The name of this Mac in the note of the owner. The iPhone compares it with the Mac that it knows from Tailscale.
    public var macID: String? { state.mac }

    public var status: CloudStatus {
        if let stopped = state.stopped { return state.isSignedOut == true ? .noAccount : stopped == Self.otherMac ? .otherMac : .stopped(stopped) }
        return !hasLink ? waiting : isFull ? .full : state.lastCall == nil ? .waitsForPhone : .ready
    }

    /// The key of another Mac can come before the next look at the note. When the keys cannot be read, nothing changes.
    private var isOwner: Bool {
        guard let newest = try? keys.newest(), let mac = newest.mac else { return true }
        return mac == state.mac
    }

    private func stop(_ reason: String) {
        forgetAll(stopped: reason)
        note("iCloud: the link stopped: \(reason)")
    }

    private func forgetAll(stopped: String?) {
        hasLink = false
        state = State(lastCall: state.lastCall, stopped: stopped, mac: state.mac, account: state.account, isSignedOut: state.isSignedOut)
        files.removeOthers(out: [], came: [])
        save()
    }

    /// Takes the link when no Mac has it. `takeOver`: the person said yes at this Mac now. Nothing else moves the link.
    public func start(takeOver: Bool = false) async {
        files.removeOthers(out: Set(state.sent.filter { !$0.value.isSaved }.keys), came: Set(state.calls.filter { $0.value.parts == nil }.keys))
        await setUp(takeOver)
        guard state.stopped == nil else { return }
        await giveAgain()
        kick()
    }

    /// The person wants to use this Mac, after a stop too.
    public func goOn() async { await start(takeOver: true) }

    /// One at a time.
    private func setUp(_ takeOver: Bool = false) async {
        let before = settingUp
        let work = Task {
            await before?.value
            await trySetUp(takeOver)
        }
        settingUp = work
        await work.value
    }

    private func trySetUp(_ takeOver: Bool) async {
        defer { save() }
        if takeOver { (state.stopped, state.account, state.isSignedOut) = (nil, nil, nil) }
        let account = await link.account()
        guard case .ready(let person) = account else {
            waiting = CloudStatus(account) ?? .notReachable
            if account != .notReachable { hasLink = false } // what it has stays, and goes on later
            return
        }
        if let known = state.account, known != person {
            state.isSignedOut = nil
            if state.stopped != Self.otherAccount { stop(Self.otherAccount) }
            return
        }
        if state.isSignedOut == true { // the same person is back
            (state.stopped, state.isSignedOut) = (nil, nil)
            note("iCloud: signed in again")
        }
        guard state.stopped == nil, let mac = state.mac else { return }
        state.account = person

        let owner: CloudOwner?
        do { owner = try await link.owner() } catch CloudProblem.deleted {
            guard takeOver else { return stop(CloudProblem.deletedText) }
            owner = nil
        } catch { return waiting = .notReachable } // nothing changes
        let newest: TransferKey?
        do { newest = try keys.newest() } catch { return waiting = .keychainFailed }
        guard state.stopped == nil else { return } // something came meanwhile
        if !takeOver, let other = owner?.mac ?? newest?.mac, other != mac { return stop(Self.otherMac) }
        if let owner, owner.mac == mac, owner.key == newest?.id, !owner.isOff { return hasLink = true }

        // Newer than all others, also when the clock of another Mac is wrong, or its key did not come here yet.
        let last = [newest?.madeAt, owner?.madeAt].compactMap { $0 }.max()?.addingTimeInterval(1) ?? .distantPast
        let known = newest.flatMap { $0.mac == mac && (owner == nil || owner?.mac == mac) ? $0 : nil }
        let key = known ?? .new(at: max(clock(), last), mac: mac)
        do {
            // The note first. A key that loses the race must never exist: the iPhone would use it.
            let now = try await link.setOwner(CloudOwner(mac: mac, key: key.id, madeAt: key.madeAt), after: owner)
            guard now.mac == mac else { return stop(Self.otherMac) }
            guard state.stopped == nil else { return }
        } catch CloudProblem.full { return waiting = .full } catch CloudProblem.deleted { return stop(CloudProblem.deletedText) } catch { return waiting = .notReachable }
        if known == nil {
            do { try keys.add(key) } catch { return waiting = .keychainFailed } // the next look makes another one
            note("iCloud: a new key was made")
        }
        hasLink = true
    }

    private func giveAgain() async {
        for name in state.removing { await link.remove(name, from: .toMac) }
        for (name, one) in state.sent where !one.isSaved { await link.put(name, in: .toPhone, file: files.out(name)) }
    }

    @discardableResult
    private func save() -> Bool {
        do { try files.save(state) } catch {
            note("iCloud: the notes could not be saved")
            return false
        }
        return true
    }

    // MARK: Events

    /// False when the notes could not be saved: after a new start, this desk would know nothing of the event.
    @discardableResult
    public func handle(_ event: CloudEvent) async -> Bool {
        switch event {
        // These are for the other Mac. With this one, the iPhone starts with a new key.
        case .came where state.stopped == Self.otherMac, .cameWithoutFile where state.stopped == Self.otherMac: return true
        case .came(let name, let data, let landedAt):
            guard CloudName.callID(name) != nil else { break }
            state.missing.remove(name)
            // It came two times: from the engine and from a look. When its answer was lost, the iPhone sends a new call.
            if state.calls[name] != nil { break }
            if state.removing.contains(name) || state.done?[name] != nil {
                state.removing.insert(name)
                break
            }
            do { try data.write(to: files.came(name), options: .atomic) } catch { // the disk is full, perhaps
                state.missing.insert(name)
                note("iCloud: a message could not be written")
                break
            }
            state.calls[name] = .init(cameAt: clock(), landedAt: landedAt)
        case .cameWithoutFile(let name):
            if CloudName.callID(name) != nil, state.calls[name] == nil, !state.removing.contains(name), state.done?[name] == nil { state.missing.insert(name) }
        case .saved(let name, _), .notSaved(let name, .stillThere): savedReply(name)
        case .notSaved(let name, let problem):
            guard state.sent[name] != nil else { break }
            note("iCloud: an answer was not saved: \(problem)")
            if problem == .full { isFull = true }
            guard let call = call(of: name), state.calls[call]?.parts != nil else { forget(name); break } // a library: a new one comes
            // The answer needs space, and the call takes it. The Mac has its content, and the iPhone still has its own.
            if state.calls[call]?.madeSpace == false {
                state.calls[call]?.madeSpace = true
                state.removing.insert(call)
                await link.remove(call, from: .toMac)
            }
        case .removed(let name):
            state.missing.remove(name)
            if state.removing.remove(name) != nil, let parts = state.calls[name]?.parts {
                for part in parts { await link.put(part, in: .toPhone, file: files.out(part)) } // there is space now
            }
        case .cleared(let reason):
            stop(reason)
        case .signedOut:
            guard state.stopped == nil else { break }
            state.isSignedOut = true
            stop(Self.signedOut)
        case .note(let text):
            // Nothing to work on. A failed send says this, and a new send for it would never end.
            note("iCloud: \(text)")
            return true
        }
        let isKept = save()
        kick()
        return isKept
    }

    private func call(of reply: String) -> String? { state.calls.first { $0.value.parts?.contains(reply) == true }?.key }

    private func savedReply(_ name: String) {
        guard state.sent[name] != nil else { return }
        state.sent[name]?.isSaved = true
        isFull = false
        files.remove(files.out(name))
        guard let call = call(of: name) else { return }
        state.calls[call]?.parts?.remove(name)
        guard state.calls[call]?.parts?.isEmpty == true else { return }
        end(call) // `work` asks for the deletion, outside the handler
    }

    private func end(_ call: String) {
        state.calls[call] = nil
        state.removing.insert(call)
        state.done = (state.done ?? [:]).merging([call: clock()]) { $1 }
    }

    private func forget(_ reply: String) {
        state.sent[reply] = nil
        files.remove(files.out(reply))
    }

    // MARK: Work

    private func kick() {
        mustWork = true
        guard work == nil else { return }
        // Detached: a plain `Task` would still count as the callback of the engine, and its first send would end the app.
        work = Task.detached { await self.workAll() }
    }

    private func workAll() async {
        while mustWork {
            mustWork = false
            await workOnce()
        }
        work = nil
    }

    /// For the tests.
    func idle() async { while let work { await work.value } }

    private func workOnce() async {
        guard state.stopped == nil, hasLink else { return }
        guard isOwner else { return stop(Self.otherMac) }
        for name in state.removing { await link.remove(name, from: .toMac) }
        if !state.removing.isEmpty { await link.send() }
        // The oldest first, one at a time.
        for (name, call) in state.calls.sorted(by: { ($0.value.landedAt ?? $0.value.cameAt) < ($1.value.landedAt ?? $1.value.cameAt) }) where call.parts == nil {
            guard state.stopped == nil, hasLink else { return }
            await answer(name, call)
        }
    }

    private func answer(_ name: String, _ call: State.Call) async {
        let header: CloudCall, body: Data
        do {
            let sealed = try Data(contentsOf: files.came(name))
            (header, body) = try CloudFrame.decode(CloudCall.self, CloudSeal.open(sealed, keys: keys.keys().filter { $0.mac == nil || $0.mac == state.mac }, box: .toMac, name: name))
            guard CloudName.call(header.id) == name else { throw CloudSealError.damaged }
        } catch CloudSealError.damaged {
            // No answer: the iPhone still has everything, and sends it again.
            note("iCloud: a message could not be opened")
            drop(name)
            return kick()
        } catch CloudSealError.unknownKey {
            if locked.insert(name).inserted { note("iCloud: a message has a key that this Mac does not have. The iPhone sends it again with the newest key") }
            return
        } catch { return } // the key is not here yet, or the file cannot be read now: `look` tries again
        state.lastCall = clock()
        let answer = await self.answer(header, body)
        guard state.calls[name]?.parts == nil, state.calls[name] != nil, state.stopped == nil else { return }
        do {
            guard try await send(answer, to: header, name, call) else { return } // no space for it now
            files.remove(files.came(name))
            save()
            await link.send()
        } catch { // `look` tries it again
            note("iCloud: an answer could not be made")
            for part in state.sent.keys where part.hasPrefix("reply-\(header.id.uuidString)-") { forget(part) }
            save()
        }
    }

    private func drop(_ call: String) {
        end(call)
        files.remove(files.came(call))
        save()
    }

    private func answer(_ call: CloudCall, _ body: Data) async -> HTTPAnswer {
        // Live audio needs seconds, and iCloud needs minutes.
        guard call.target != "/v1/live" else { return .problem(404, "There is nothing here.") }
        var headers: [String: String] = [:]
        for (name, value) in call.headers { headers[name.lowercased()] = value }
        // An iPhone that was removed here, or has an old code, gets the same answer as over Tailscale.
        if let mark = headers[CloudMark.header.lowercased()], await !knows(mark) { return .problem(401, "This key is not accepted.") }
        headers["transfer-encoding"] = nil
        headers["content-length"] = "\(body.count)"
        headers["authorization"] = "Bearer \(router.key)"
        let head = HTTPRequestHead(method: call.method, target: call.target, headers: headers)
        if let refusal = router.refusal(head) { return refusal }
        return await router.answer(head, body: body)
    }

    private var bytesWaiting: Int { state.sent.values.reduce(0) { $0 + $1.bytes } }

    /// False when the answers before it must go first.
    private func send(_ answer: HTTPAnswer, to call: CloudCall, _ name: String, _ came: State.Call) async throws -> Bool {
        var answer = answer
        var size = switch answer.body {
        case .data(let data): data.count
        case .file(let file): (try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.intValue ?? 0 // a URL keeps an old size
        }
        if size > CloudLimits.toPhone { // it can never go this way
            answer = .problem(413, "This is too large for iCloud.")
            size = 0
        }
        guard size == 0 || bytesWaiting + size <= CloudLimits.toPhone else { return false }
        var header = CloudReply(call: call.id, madeAt: clock(), status: answer.status, headers: answer.headers, landedAt: came.landedAt)
        var parts: Set<String> = []
        switch answer.body {
        case .data(let data):
            let packed = CloudPack.pack(data)
            header.isPacked = packed != nil
            parts.insert(try write(header, packed ?? data, CloudName.reply(call.id, 0)))
        case .file(let file):
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            header.parts = max(1, (size + CloudLimits.part - 1) / CloudLimits.part)
            for part in 0..<header.parts {
                header.part = part
                let data = try handle.read(upToCount: CloudLimits.part) ?? Data()
                // The file changed meanwhile. The call is tried again.
                guard data.count == min(CloudLimits.part, size - part * CloudLimits.part) else { throw CloudProblem.other("changed") }
                parts.insert(try write(header, data, CloudName.reply(call.id, part)))
            }
        }
        state.calls[name]?.parts = parts
        save() // before iCloud can say that it has one
        for part in parts.sorted() { await link.put(part, in: .toPhone, file: files.out(part)) }
        return true
    }

    private func write(_ header: CloudReply, _ content: Data, _ name: String) throws -> String {
        guard let key = try keys.newest() else { throw CloudSealError.unknownKey }
        let sealed = try CloudSeal.seal(CloudFrame.encode(header, content), with: key, box: .toPhone, name: name)
        try sealed.write(to: files.out(name), options: .atomic)
        state.sent[name] = .init(bytes: sealed.count, at: clock())
        return name
    }

    // MARK: The library, and the clock

    /// Sends the library by itself, so that it is there when the person opens the iPhone. Nil from `make`: not a new one.
    /// `make` gets the revision that was sent last.
    public func sendLibrary(_ make: @Sendable (String?) async throws -> LibrarySnapshot?) async {
        let now = clock()
        guard state.stopped == nil, hasLink, isOwner, !isMakingLibrary, let lastCall = state.lastCall, now.timeIntervalSince(lastCall) < CloudLimits.silence,
              state.lastLibrary.map({ now.timeIntervalSince($0) >= CloudLimits.libraryEvery }) ?? true else { return }
        isMakingLibrary = true
        defer { isMakingLibrary = false }
        do {
            guard let library = try await make(state.library), state.stopped == nil else { return }
            let data = try PhoneLink.encoder.encode(library), packed = CloudPack.pack(data)
            // The one before it is old now.
            for name in state.sent.keys where name.hasPrefix("library-") {
                forget(name)
                await link.remove(name, from: .toPhone)
            }
            guard state.stopped == nil else { return } // the account can have changed meanwhile
            guard bytesWaiting + (packed ?? data).count <= CloudLimits.toPhone else { return }
            let name = try write(CloudReply(madeAt: now, isPacked: packed != nil), packed ?? data, CloudName.library(UUID()))
            (state.lastLibrary, state.library) = (now, library.revision)
            save()
            await link.put(name, in: .toPhone, file: files.out(name))
            await link.send()
        } catch { note("iCloud: the library could not be sent") }
    }

    /// The seconds until the next `fetch`. An iPhone that was here just now can ask more, and a person waits 2 minutes for an
    /// answer. One question without news is one small request.
    public var pause: TimeInterval { Self.pause(lastCall: state.lastCall, at: clock()) }
    static func pause(lastCall: Date?, at now: Date) -> TimeInterval {
        guard let lastCall else { return 300 }
        let silence = abs(now.timeIntervalSince(lastCall))
        return silence < 600 ? 20 : silence < CloudLimits.silence ? 60 : 300
    }

    /// Only asks for new calls: a push can be late or missing.
    public func fetch() async {
        guard state.stopped == nil, hasLink else { return }
        if missingPause.isOver(at: clock(), isEmpty: state.missing.isEmpty) { for name in state.missing { await link.again(name, from: .toMac) } }
        await link.fetch()
    }

    /// Each 15 minutes, after a wake from sleep, and after a change of the account.
    public func look() async {
        await setUp()
        state.done = state.done?.filter { abs(clock().timeIntervalSince($0.value)) < Self.doneFor }
        guard state.stopped == nil, hasLink else { return }
        for name in state.missing { await link.again(name, from: .toMac) }
        for (name, one) in state.sent {
            let age = clock().timeIntervalSince(one.at)
            if one.isSaved, age >= CloudLimits.silence {
                await link.remove(name, from: .toPhone) // that iPhone does not come back
                state.sent[name] = nil
            } else if one.isSaved, age >= Self.askAgainAfter {
                if await link.isThere(name, in: .toPhone) == false { state.sent[name] = nil } // the iPhone took it
            } else if !one.isSaved {
                await link.put(name, in: .toPhone, file: files.out(name))
            }
        }
        save()
        await link.look()
        kick()
    }

    /// For a person who turns the link off: nothing of it stays here or in iCloud.
    public func removeAll() async {
        for name in Set(state.calls.keys).union(state.removing).union(state.missing) { await link.remove(name, from: .toMac) }
        for name in state.sent.keys { await link.remove(name, from: .toPhone) }
        let hadLink = hasLink, mac = state.mac
        state.isSignedOut = nil
        forgetAll(stopped: nil)
        waiting = .starting
        await link.send()
        // The iPhone can say why nothing goes on.
        guard hadLink, let owner = try? await link.owner(), owner.mac == mac else { return }
        var off = owner
        off.isOff = true
        _ = try? await link.setOwner(off, after: owner)
    }
}
