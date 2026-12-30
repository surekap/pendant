import Foundation
import XCTest
@testable import PendantKit

/// Apple's engine ends the app when a task from its callback asks for a send or a look, also a plain `Task` that was only
/// started there: it inherits the task-local values of the callback.
enum EngineCallback {
    @TaskLocal static var isInside = false
    static func check(_ what: String) { if isInside { XCTFail("BUG IN CLIENT OF CLOUDKIT: \(what) from a callback of the engine") } }
}

/// A false iCloud in memory. Nothing happens before `sync`.
actor MemoryCloud {
    private struct Record { var data: Data; var landedAt: Date; var order: Int }
    private var boxes: [CloudBox: [String: Record]] = [:]
    private(set) var highestBytes = 0
    private(set) var owner: CloudOwner?
    private var order = 0
    private var capacity: Int
    private let clock: @Sendable () -> Date

    init(capacity: Int = 5_000_000_000, clock: @escaping @Sendable () -> Date) { (self.capacity, self.clock) = (capacity, clock) }

    var bytes: Int { boxes.values.reduce(0) { $0 + $1.values.reduce(0) { $0 + $1.data.count } } }
    func names(_ box: CloudBox) -> [String] { boxes[box, default: [:]].keys.sorted() }
    var isEmpty: Bool { boxes.values.allSatisfy(\.isEmpty) }
    func setCapacity(_ bytes: Int) { capacity = bytes }

    func save(_ name: String, _ data: Data, _ box: CloudBox) -> Result<Date, CloudProblem> {
        if boxes[box]?[name] != nil { return .failure(.stillThere) }
        guard bytes + data.count <= capacity else { return .failure(.full) }
        order += 1
        boxes[box, default: [:]][name] = Record(data: data, landedAt: clock(), order: order)
        highestBytes = max(highestBytes, bytes)
        return .success(clock())
    }

    func change(_ name: String, in box: CloudBox, _ change: @Sendable (inout Data) -> Void) {
        guard var record = boxes[box]?[name] else { return }
        change(&record.data)
        boxes[box]?[name] = record
    }

    func setOwner(_ new: CloudOwner, after before: CloudOwner?) throws -> CloudOwner {
        if let owner, owner != before { return owner }
        guard bytes < capacity else { throw CloudProblem.full }
        owner = new
        return new
    }

    func remove(_ name: String, _ box: CloudBox) { boxes[box]?[name] = nil }
    func get(_ name: String, _ box: CloudBox) -> (Data, Date)? { boxes[box]?[name].map { ($0.data, $0.landedAt) } }

    func after(_ last: Int, in box: CloudBox, limit: Int = .max) -> (items: [(String, Data, Date)], last: Int) {
        let new = boxes[box, default: [:]].filter { $0.value.order > last }.sorted { $0.value.order < $1.value.order }.prefix(limit)
        return (new.map { ($0.key, $0.value.data, $0.value.landedAt) }, new.last?.value.order ?? last)
    }
}

/// The answers of the false iCloud to a look, two messages at a time.
private struct MemoryServer: CloudServer {
    let cloud: MemoryCloud, box: CloudBox, faults: MemoryLink.Faults

    func changes(after token: Data?) async throws -> CloudPage {
        let last = token.flatMap { Int(String(decoding: $0, as: UTF8.self)) } ?? 0
        let new = await cloud.after(last, in: box, limit: 2)
        let items = new.items.map { name, data, date -> CloudPage.Item in
            faults.withoutFile ? .event(.cameWithoutFile(name: name)) : data.count > 1_000 ? .large(name) : .event(.came(name: name, data: data, landedAt: date))
        }
        return CloudPage(items: items, token: Data("\(new.last)".utf8), hasMore: items.count == 2)
    }

    func message(_ name: String) async -> CloudEvent? { await cloud.get(name, box).map { .came(name: name, data: $0.0, landedAt: $0.1) } }
}

/// One device at the false iCloud.
actor MemoryLink: CloudLink {
    /// What goes wrong.
    struct Faults: Sendable {
        var isOffline = false, twice = false, backwards = false
        /// iCloud says "saved", and the message is gone.
        var loses = false
        /// The device hears nothing of its own saves and deletions.
        var isSilent = false
        /// The messages come without their content.
        var withoutFile = false
        /// Each send fails and says so, as without a network.
        var sendFails = false
        var account = CloudAccount.ready("person")
        /// The answer about the owner is from before another Mac wrote its note.
        var seesNoOwner = false
        /// Apple's push does not come. Then the engine knows of no change, and its own fetch asks nobody.
        var noPush = false
    }

    private let cloud: MemoryCloud, reads: CloudBox
    private var last = 0
    private var puts: [(name: String, box: CloudBox, file: URL)] = [], removals: [(CloudBox, String)] = [], agains: [String] = []
    private var handler: (@Sendable (CloudEvent) async -> Bool)?
    private var faults = Faults()
    /// Sends that were asked for.
    private(set) var sends = 0, askedAgain = 0
    /// Runs at the next send, before anything goes out.
    private var atNextSend: (@Sendable () -> Void)?

    private let fetcher = CloudFetch(file: FileManager.default.temporaryDirectory.appendingPathComponent("look-\(UUID().uuidString).json"))

    init(_ cloud: MemoryCloud, reads: CloudBox) { (self.cloud, self.reads) = (cloud, reads) }

    func start(_ handler: @escaping @Sendable (CloudEvent) async -> Bool) { self.handler = handler }
    func stop() {
        EngineCallback.check("a stop")
        handler = nil
    }
    func account() -> CloudAccount { faults.isOffline ? .notReachable : faults.account }
    func owner() async throws -> CloudOwner? {
        if faults.isOffline { throw CloudProblem.other("offline") }
        return faults.seesNoOwner ? nil : await cloud.owner
    }
    func setOwner(_ new: CloudOwner, after before: CloudOwner?) async throws -> CloudOwner {
        if faults.isOffline { throw CloudProblem.other("offline") }
        return try await cloud.setOwner(new, after: before)
    }
    /// As the sync engine tells it.
    func signOut() async {
        faults.account = .missing
        await tell(.signedOut)
    }
    func set(_ change: @Sendable (inout Faults) -> Void) { change(&faults) }
    func atNextSend(_ work: @escaping @Sendable () -> Void) { atNextSend = work }
    /// A new start of the app: the link forgets what it did not send.
    func forgetAll() async {
        await fetcher.stop() // a new app has a new one
        (puts, removals, agains) = ([], [], [])
    }

    /// The app ended before the engine noted what it had fetched.
    func showAllAgain() { last = 0 }

    func put(_ name: String, in box: CloudBox, file: URL) {
        puts.removeAll { $0.name == name }
        puts.append((name, box, file))
    }
    func remove(_ name: String, from box: CloudBox) {
        puts.removeAll { $0.name == name && $0.box == box }
        if !removals.contains(where: { $0 == (box, name) }) { removals.append((box, name)) }
    }
    func again(_ name: String, from box: CloudBox) {
        askedAgain += 1
        agains.append(name)
    }
    func isThere(_ name: String, in box: CloudBox) async -> Bool? { faults.isOffline ? nil : await cloud.get(name, box) != nil }
    func send() async {
        sends += 1
        EngineCallback.check("a send")
        atNextSend?()
        atNextSend = nil
        if faults.sendFails { await handler?(.note("send: failed")) }
    }
    func fetch() async {
        EngineCallback.check("a fetch")
        guard !faults.isOffline, handler != nil, case .ready(let person) = faults.account else { return }
        await fetcher.run(for: person, at: MemoryServer(cloud: cloud, box: reads, faults: faults)) { event in
            let isKept = await self.tell(event)
            return await self.handler != nil && isKept
        }
    }
    func look() async {
        await fetch()
        await sync()
    }

    @discardableResult
    private func tell(_ event: CloudEvent) async -> Bool { await EngineCallback.$isInside.withValue(true) { await handler?(event) ?? false } }

    /// Sends and gets everything that is there now. True when something happened.
    @discardableResult
    func sync() async -> Bool {
        guard !faults.isOffline, handler != nil, case .ready = faults.account else { return false }
        let (puts, removals, agains) = (puts, removals, agains)
        (self.puts, self.removals, self.agains) = ([], [], [])
        for (box, name) in removals {
            await cloud.remove(name, box)
            if !faults.isSilent { await tell(.removed(name: name)) }
        }
        for one in puts {
            guard let data = try? Data(contentsOf: one.file) else { continue }
            let result = await cloud.save(one.name, data, one.box)
            if faults.loses { await cloud.remove(one.name, one.box) }
            guard !faults.isSilent else { continue }
            switch result {
            case .success(let date): await tell(.saved(name: one.name, landedAt: date))
            case .failure(let problem): await tell(.notSaved(name: one.name, problem))
            }
        }
        for name in agains {
            if let (data, date) = await cloud.get(name, reads) { await tell(.came(name: name, data: data, landedAt: date)) } else { await tell(.removed(name: name)) }
        }
        guard !faults.noPush else { return !puts.isEmpty || !removals.isEmpty || !agains.isEmpty }
        var new = await cloud.after(last, in: reads)
        last = new.last
        if faults.backwards { new.items.reverse() }
        for (name, data, date) in new.items {
            for _ in 0..<(faults.twice ? 2 : 1) {
                await tell(faults.withoutFile ? .cameWithoutFile(name: name) : .came(name: name, data: data, landedAt: date))
            }
        }
        return !puts.isEmpty || !removals.isEmpty || !agains.isEmpty || !new.items.isEmpty
    }
}

final class Shared<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var inner: Value
    init(_ value: Value) { inner = value }
    var value: Value { get { lock.withLock { inner } } set { lock.withLock { inner = newValue } } }
    func change(_ change: (inout Value) -> Void) { lock.withLock { change(&inner) } }
}

final class MemoryKeys: CloudKeys, @unchecked Sendable {
    private let all = Shared<[TransferKey]>([])
    func keys() throws -> [TransferKey] { all.value }
    func add(_ key: TransferKey) throws { all.change { $0.append(key) } }
    /// iCloud Keychain brings what the other device has.
    func take(_ other: MemoryKeys) { all.change { mine in mine += other.all.value.filter { !mine.contains($0) } } }
}
