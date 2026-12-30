import Domain
import Foundation

public enum CloudProblem: Error, Equatable, Sendable {
    /// The iCloud storage of the person is full.
    case full
    /// A message with this name is there already.
    case stillThere
    /// A person deleted the data of the app in the settings of iCloud.
    case deleted
    static let deletedText = "The data of this app was deleted in the iCloud settings."
    /// The link itself does not try again. The text has no personal data.
    case other(String)
}

public enum CloudEvent: Sendable {
    /// iCloud has it. This confirms nothing.
    case saved(name: String, landedAt: Date?)
    case notSaved(name: String, CloudProblem)
    case removed(name: String)
    case came(name: String, data: Data, landedAt: Date?)
    /// A message of the other device that could not be downloaded. Ask with `again`.
    case cameWithoutFile(name: String)
    /// A person deleted the data in the Settings, or changed the account. Nothing may be sent again without their yes.
    case cleared(String)
    /// With the same account, it goes on by itself.
    case signedOut
    case note(String)
}

/// The way to iCloud. The real one is `CloudKitLink`. It keeps no files: those belong to the two desks, which give all of
/// their open work again after each start.
public protocol CloudLink: Sendable {
    /// Before the start of the desk, which then gives all its open work.
    /// The handler returns false when it could not keep the event on the disk. Then a look brings it again.
    func start(_ handler: @escaping @Sendable (CloudEvent) async -> Bool) async
    func stop() async
    func account() async -> CloudAccount
    /// Which Mac has the link. Asks iCloud itself, and throws when it cannot be asked.
    func owner() async throws -> CloudOwner?
    /// Writes the note only when `before` is still there. Gives back who has the link now.
    func setOwner(_ new: CloudOwner, after before: CloudOwner?) async throws -> CloudOwner
    /// The file stays until `saved` or `notSaved`.
    func put(_ name: String, in box: CloudBox, file: URL) async
    func remove(_ name: String, from box: CloudBox) async
    /// Gets one message a second time, because iCloud shows each only one time. `came` or `removed` follows.
    func again(_ name: String, from box: CloudBox) async
    /// Nil when iCloud cannot be asked now.
    func isThere(_ name: String, in box: CloudBox) async -> Bool?
    /// Sends what waits, now. Not from the handler of the events, and not from a plain `Task` that was started there: use
    /// `Task.detached`. Apple's engine ends the app for this. `CloudCallback` is the safety net.
    func send() async
    /// Asks iCloud itself for new messages, also when no push came. A message can come two times: from here and from the
    /// engine. The same rule.
    func fetch() async
    /// Gets and sends, now. The same rule.
    func look() async
}

/// When messages that did not come whole are asked for again. Each try gets the whole file, so the pause grows.
struct MissingPause {
    static let first: TimeInterval = 60, longest: TimeInterval = 900
    private var last: Date?, pause = first

    mutating func isOver(at now: Date, isEmpty: Bool) -> Bool {
        if isEmpty { self = MissingPause() }
        guard !isEmpty else { return false }
        if let last {
            guard abs(now.timeIntervalSince(last)) >= pause else { return false }
            pause = min(pause * 2, Self.longest)
        }
        last = now
        return true
    }
}

/// The files and the notes of one desk. Names come from `CloudName` only.
struct CloudFiles: Sendable {
    let folder: URL

    init(folder: URL) throws {
        self.folder = folder
        for name in ["out", "in"] { try FileManager.default.createDirectory(at: folder.appendingPathComponent(name), withIntermediateDirectories: true) }
    }

    func out(_ name: String) -> URL { folder.appendingPathComponent("out/\(name)") }
    func came(_ name: String) -> URL { folder.appendingPathComponent("in/\(name)") }
    func remove(_ file: URL) { try? FileManager.default.removeItem(at: file) }

    func removeOthers(out: Set<String>, came: Set<String>) {
        for (place, kept) in [("out", out), ("in", came)] {
            let place = folder.appendingPathComponent(place)
            for name in (try? FileManager.default.contentsOfDirectory(atPath: place.path)) ?? [] where !kept.contains(name) { remove(place.appendingPathComponent(name)) }
        }
    }

    /// Notes that cannot be read give an empty state. That loses no recording: the iPhone sends its pages again.
    func load<State: Decodable>(_ type: State.Type) -> State? {
        (try? Data(contentsOf: folder.appendingPathComponent("state.json"))).flatMap { try? PhoneLink.decoder.decode(type, from: $0) }
    }

    func save(_ state: some Encodable) throws {
        try PhoneLink.encoder.encode(state).write(to: folder.appendingPathComponent("state.json"), options: .atomic)
    }
}
