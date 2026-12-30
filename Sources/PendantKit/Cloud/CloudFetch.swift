import Foundation

/// What is new in one box since a token, as iCloud itself says it.
struct CloudPage: Sendable {
    enum Item: Sendable {
        case event(CloudEvent)
        /// A message with a file of its own. It is asked for alone, so that never two of them are in memory.
        case large(String)
    }
    var items: [Item]
    var token: Data
    var hasMore = false
}

enum CloudFetchProblem: Error, Equatable {
    /// iCloud does not know the token any more. All that waits is asked for again.
    case oldToken
    /// Nobody made the boxes yet.
    case noBox
    /// A person deleted the data of the app in the settings of iCloud.
    case deleted
    /// iCloud wants no question for so many seconds.
    case later(TimeInterval)
    case other(String)
}

protocol CloudServer: Sendable {
    /// Throws a `CloudFetchProblem`. A token of nil: all that is there.
    func changes(after token: Data?) async throws -> CloudPage
    /// Nil when it is gone. Throws only `CloudFetchProblem.later`.
    func message(_ name: String) async throws -> CloudEvent?
}

/// Asks iCloud itself for new messages.
///
/// `CKSyncEngine.fetchChanges` asks only for zones that the engine knows as changed, and it knows this from a push. Without
/// one it ends at once and says nothing. On 29 December 2026, two looks missed the calls of 28 minutes in this way.
///
/// The engine goes on with its own pushes and its own token, so a message can come two times, also at the same time. The two
/// desks must take that.
actor CloudFetch {
    private struct Saved: Codable { var person: String; var token: Data }

    /// After a full disk, for example: to ask at once would get the same files again and again.
    static let pauseAfterAProblem: TimeInterval = 300

    private let file: URL
    private let clock: @Sendable () -> Date
    private var running: Task<Void, Never>?
    /// Another number: what still runs belongs to another account or another start, and may save nothing.
    private var round = 0
    /// No question between these times. The first one is there for a clock that is set back.
    private var quiet: ClosedRange<Date>?
    private var lastProblem: String?

    init(file: URL, clock: @escaping @Sendable () -> Date = { Date() }) { (self.file, self.clock) = (file, clock) }

    /// One at a time: a second caller waits for the first one. `tell` gives an event to the desk and returns when the desk has
    /// it on the disk. It returns false when nobody takes it any more, or when it could not be kept. `person`: a token is only good for one account.
    func run(for person: String, at server: some CloudServer, tell: @escaping @Sendable (CloudEvent) async -> Bool) async {
        if let running { return await running.value }
        let work = Task { await get(person, server, tell) }
        running = work
        await work.value
        running = nil
    }

    /// The data was deleted, or the account is another one.
    func forget() {
        round += 1
        quiet = nil
        try? FileManager.default.removeItem(at: file)
    }

    /// What still runs may not say that a message was taken.
    func stop() {
        round += 1
        quiet = nil
    }

    private func wait(_ seconds: TimeInterval) {
        let now = clock()
        quiet = now...now.addingTimeInterval(max(seconds, 0))
    }

    private func get(_ person: String, _ server: some CloudServer, _ tell: @Sendable (CloudEvent) async -> Bool) async {
        if let quiet, quiet.contains(clock()), clock() < quiet.upperBound { return }
        let mine = round
        let saved = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Saved.self, from: $0) }
        var token = saved?.person == person ? saved?.token : nil
        let hadToken = token != nil
        do {
            var hasMore = true, mayBeginAgain = true
            while hasMore {
                let page: CloudPage
                do { page = try await server.changes(after: token) } catch CloudFetchProblem.oldToken where token != nil && mayBeginAgain {
                    (token, mayBeginAgain) = (nil, false)
                    continue
                }
                for item in page.items {
                    let event: CloudEvent
                    switch item {
                    case .event(let one): event = one
                    case .large(let name):
                        guard let one = try await server.message(name) else { continue }
                        event = one
                    }
                    guard round == mine else { return }
                    guard await tell(event) else {
                        if round == mine { wait(Self.pauseAfterAProblem) }
                        return
                    }
                }
                guard round == mine else { return }
                // Only now: after an end of the app before this, the same messages come again.
                do { try JSONEncoder().encode(Saved(person: person, token: page.token)).write(to: file, options: .atomic) } catch {
                    wait(Self.pauseAfterAProblem)
                    throw CloudFetchProblem.other("the token could not be saved")
                }
                (token, hasMore) = (page.token, page.hasMore)
            }
            (lastProblem, quiet) = (nil, nil)
        } catch CloudFetchProblem.noBox {
            if round == mine { try? FileManager.default.removeItem(at: file) }
        } catch CloudFetchProblem.deleted {
            guard round == mine else { return }
            forget()
            // Without a token, this device never used the boxes, and the desk finds out about the owner by itself.
            if hadToken { _ = await tell(.cleared(CloudProblem.deletedText)) }
        } catch {
            guard round == mine else { return }
            let text: String
            switch error {
            case CloudFetchProblem.later(let seconds):
                wait(seconds)
                text = "iCloud asks for a pause"
            case CloudFetchProblem.other(let what): text = what
            default: text = "iCloud does not take its own token"
            }
            // It is asked often. One line for each kind of problem is enough.
            guard text != lastProblem else { return }
            lastProblem = text
            _ = await tell(.note("look: \(text)"))
        }
    }
}
